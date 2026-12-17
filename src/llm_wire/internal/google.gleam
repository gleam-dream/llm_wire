import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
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
    text_buffer: String,
    tool_buffers: Dict(String, ToolBuffer),
    tool_order: List(String),
    seen_call_ids: List(String),
    total_text_bytes: Int,
    total_argument_bytes: Int,
    response_bytes_observed: Bool,
    semantic_progress_observed: Bool,
    terminal_outcome: Option(stream_types.TerminalOutcome),
    response_id: Option(String),
    usage: Option(message.Usage),
    provider_parts: List(String),
  )
}

pub type ToolBuffer {
  ToolBuffer(
    call_id: String,
    provider_id: Option(String),
    name: String,
    arguments: String,
    provider_state: Option(String),
  )
}

pub fn new(limits: limits.Limits) -> Reducer {
  Reducer(
    limits: limits,
    text_buffer: "",
    tool_buffers: dict.new(),
    tool_order: [],
    seen_call_ids: [],
    total_text_bytes: 0,
    total_argument_bytes: 0,
    response_bytes_observed: False,
    semantic_progress_observed: False,
    terminal_outcome: None,
    response_id: None,
    usage: None,
    provider_parts: [],
  )
}

pub fn terminal(reducer: Reducer) -> Option(stream_types.TerminalOutcome) {
  reducer.terminal_outcome
}

/// The Gemini reducer recognises no provider-hosted tool, and application
/// function calls run only in the application, so a failure it reports never
/// leaves a hosted effect unknown.
pub fn retry_evidence(
  reducer: Reducer,
  classification: stream_types.RetryClassification,
) -> stream_types.RetryEvidence {
  stream_types.RetryEvidence(
    classification: classification,
    response_bytes_observed: reducer.response_bytes_observed,
    semantic_progress_observed: reducer.semantic_progress_observed,
  )
}

pub fn step(
  reducer: Reducer,
  event: sse.ServerSentEvent,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case reducer.terminal_outcome {
    Some(_) -> Error(error.Protocol("Event received after stream terminal"))
    None -> {
      let with_bytes = Reducer(..reducer, response_bytes_observed: True)
      let data = string.trim(event.data)
      case data {
        "" -> Ok(#(with_bytes, []))
        _ -> handle_json_chunk(with_bytes, data)
      }
    }
  }
}

fn handle_json_chunk(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode.dynamic) {
    Error(_) -> Error(error.Protocol("Malformed Google response JSON"))
    Ok(json_val) -> process_google_payload(reducer, json_val)
  }
}

fn process_google_payload(
  reducer: Reducer,
  payload: Dynamic,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  // 1. Check for top-level error object: {"error": {"code": 400, "message": "...", "status": "..."}}
  case get_field(payload, "error") {
    Ok(error_obj) -> {
      let message =
        get_field(error_obj, "message")
        |> result.try(get_string)
        |> result.unwrap("Unknown Google API error")
      let status =
        get_field(error_obj, "status")
        |> result.try(get_string)
        |> option.from_result
      let evidence =
        retry_evidence(reducer, stream_types.RequestMayHaveReachedProvider)
      let outcome =
        stream_types.StreamFailed(error.Provider(status, message), evidence)
      Ok(#(Reducer(..reducer, terminal_outcome: Some(outcome)), []))
    }
    Error(Nil) -> {
      // 2. Check for promptFeedback block: {"promptFeedback": {"blockReason": "SAFETY"}}
      case get_field(payload, "promptFeedback") {
        Ok(feedback) ->
          case get_field(feedback, "blockReason") |> result.try(get_string) {
            Ok(reason) -> {
              let outcome =
                stream_types.StreamFailed(
                  error.ContentFiltered(error.InPrompt, reason),
                  retry_evidence(
                    reducer,
                    stream_types.RequestMayHaveReachedProvider,
                  ),
                )
              Ok(#(Reducer(..reducer, terminal_outcome: Some(outcome)), []))
            }
            Error(Nil) -> process_candidates(reducer, payload)
          }
        Error(Nil) -> process_candidates(reducer, payload)
      }
    }
  }
}

fn process_candidates(
  reducer: Reducer,
  payload: Dynamic,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  let response_id =
    get_field(payload, "responseId")
    |> result.try(get_string)
    |> option.from_result
  let current_response_id = case response_id {
    Some(_) -> response_id
    None -> reducer.response_id
  }

  // Extract usage metadata if present
  let #(reducer_with_usage, usage_progress) = extract_usage(reducer, payload)

  // Extract candidates list
  case get_field(payload, "candidates") {
    Error(Nil) -> {
      // Chunk may contain only usage or metadata without candidates
      Ok(#(
        Reducer(..reducer_with_usage, response_id: current_response_id),
        usage_progress,
      ))
    }
    Ok(candidates_val) -> {
      use candidates <- result.try(case get_list(candidates_val) {
        Ok(items) -> Ok(items)
        Error(Nil) -> Error(error.Protocol("candidates field must be an array"))
      })

      case candidates {
        [] ->
          Ok(#(
            Reducer(..reducer_with_usage, response_id: current_response_id),
            usage_progress,
          ))
        [first_candidate, ..] -> {
          // Process parts of the primary candidate
          use #(reducer_after_parts, part_progress) <- result.try(
            process_candidate_content(reducer_with_usage, first_candidate),
          )

          // Process finishReason if present
          let finish_reason =
            get_field(first_candidate, "finishReason")
            |> result.try(get_string)
            |> option.from_result

          let final_reducer =
            Reducer(..reducer_after_parts, response_id: current_response_id)

          case finish_reason {
            None ->
              Ok(#(final_reducer, list.append(usage_progress, part_progress)))
            Some(reason) -> {
              use terminated_reducer <- result.try(apply_finish_reason(
                final_reducer,
                reason,
              ))
              Ok(#(
                terminated_reducer,
                list.append(usage_progress, part_progress),
              ))
            }
          }
        }
      }
    }
  }
}

fn extract_usage(
  reducer: Reducer,
  payload: Dynamic,
) -> #(Reducer, List(message.Progress)) {
  case get_field(payload, "usageMetadata") {
    Error(Nil) -> #(reducer, [])
    Ok(meta) -> {
      // Google leaves out a count that is zero, so an absent candidate or
      // thought count reads as 0; output counts both (ADR 0020).
      let count = fn(name) {
        case get_field(meta, name) {
          Error(Nil) -> Ok(None)
          Ok(value) -> get_int(value) |> result.map(Some)
        }
      }
      case
        get_field(meta, "promptTokenCount") |> result.try(get_int),
        count("candidatesTokenCount"),
        count("thoughtsTokenCount"),
        count("cachedContentTokenCount"),
        get_field(meta, "totalTokenCount") |> result.try(get_int)
      {
        Ok(prompt), Ok(candidates), Ok(thoughts), Ok(cached), Ok(total) -> {
          let candidates = option.unwrap(candidates, 0)
          case
            prompt >= 0
            && candidates >= 0
            && option.unwrap(thoughts, 0) >= 0
            && option.unwrap(cached, 0) >= 0
            && total >= 0
          {
            True -> {
              let usage =
                message.Usage(
                  input_tokens: prompt,
                  output_tokens: candidates + option.unwrap(thoughts, 0),
                  total_tokens: total,
                  thought_tokens: thoughts,
                  // Cached tokens are part of the prompt count; Google
                  // reports no cache writes (ADR 0028).
                  cache_read_tokens: cached,
                  cache_write_tokens: None,
                )
              #(Reducer(..reducer, usage: Some(usage)), [
                message.UsageUpdate(usage),
              ])
            }
            False -> #(reducer, [])
          }
        }
        _, _, _, _, _ -> #(reducer, [])
      }
    }
  }
}

fn process_candidate_content(
  reducer: Reducer,
  candidate: Dynamic,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case get_field(candidate, "content") {
    Error(Nil) -> Ok(#(reducer, []))
    Ok(content) -> {
      case get_field(content, "parts") {
        Error(Nil) -> Ok(#(reducer, []))
        Ok(parts_val) -> {
          use parts <- result.try(case get_list(parts_val) {
            Ok(items) -> Ok(items)
            Error(Nil) -> Error(error.Protocol("parts must be an array"))
          })
          list.fold(parts, Ok(#(reducer, [])), fn(acc, part) {
            use #(curr_reducer, curr_progress) <- result.try(acc)
            use #(next_reducer, new_progress) <- result.try(process_part(
              curr_reducer,
              part,
            ))
            Ok(#(next_reducer, list.append(curr_progress, new_progress)))
          })
        }
      }
    }
  }
}

fn process_part(
  reducer: Reducer,
  part: Dynamic,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  use thought_signature <- result.try(thought_signature(part))
  use encoded_part <- result.try(
    dynamic_json(part)
    |> result.replace_error(error.Protocol(
      "Gemini model part cannot be retained in the assistant turn",
    )),
  )
  let with_provider_part =
    Reducer(..reducer, provider_parts: [
      json.to_string(encoded_part),
      ..reducer.provider_parts
    ])
  case get_field(part, "functionCall") {
    Ok(function_call) ->
      process_function_call(
        with_provider_part,
        function_call,
        thought_signature,
      )
    Error(Nil) ->
      process_part_without_thought_signature(with_provider_part, part)
  }
}

fn thought_signature(part: Dynamic) -> Result(Option(String), error.Error) {
  case get_field(part, "thoughtSignature") {
    Error(Nil) -> Ok(None)
    Ok(value) ->
      get_string(value)
      |> result.map(Some)
      |> result.replace_error(error.Protocol(
        "Gemini thoughtSignature must be a string",
      ))
  }
}

fn process_part_without_thought_signature(
  reducer: Reducer,
  part: Dynamic,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  // Check for text
  case get_field(part, "text") {
    Ok(text_val) -> {
      use text <- result.try(case get_string(text_val) {
        Ok(t) -> Ok(t)
        Error(Nil) -> Error(error.Protocol("text part must be a string"))
      })
      let delta_bytes = bit_array.byte_size(bit_array.from_string(text))
      case delta_bytes > reducer.limits.text_bytes_per_block_limit {
        True ->
          Error(error.LimitExceeded(
            limit.TextBytesPerBlock,
            reducer.limits.text_bytes_per_block_limit,
            delta_bytes,
          ))
        False -> {
          let new_total = reducer.total_text_bytes + delta_bytes
          case new_total > reducer.limits.total_text_bytes_limit {
            True ->
              Error(error.LimitExceeded(
                limit.TotalTextBytes,
                reducer.limits.total_text_bytes_limit,
                new_total,
              ))
            False -> {
              let updated =
                Reducer(
                  ..reducer,
                  text_buffer: reducer.text_buffer <> text,
                  total_text_bytes: new_total,
                  semantic_progress_observed: True,
                )
              Ok(#(updated, [message.TextDelta(block_id: "0", text: text)]))
            }
          }
        }
      }
    }
    Error(Nil) -> {
      // Check for functionCall
      Ok(#(reducer, []))
    }
  }
}

fn process_function_call(
  reducer: Reducer,
  fc: Dynamic,
  provider_state: Option(String),
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  use name_str <- result.try(
    get_field(fc, "name")
    |> result.try(get_string)
    |> result.replace_error(error.Protocol("functionCall missing name")),
  )
  use tool_name <- result.try(ids.provider_tool_name(name_str))

  let args_json = case get_field(fc, "args") {
    Ok(args_val) ->
      case dynamic_json(args_val) {
        Ok(encoded) -> json.to_string(encoded)
        Error(_) -> "{}"
      }
    Error(Nil) -> "{}"
  }

  let arg_bytes = bit_array.byte_size(bit_array.from_string(args_json))
  case arg_bytes > reducer.limits.argument_bytes_per_call_limit {
    True ->
      Error(error.LimitExceeded(
        limit.ArgumentBytesPerCall,
        reducer.limits.argument_bytes_per_call_limit,
        arg_bytes,
      ))
    False -> {
      let new_total_args = reducer.total_argument_bytes + arg_bytes
      case new_total_args > reducer.limits.total_argument_bytes_limit {
        True ->
          Error(error.LimitExceeded(
            limit.TotalArgumentBytes,
            reducer.limits.total_argument_bytes_limit,
            new_total_args,
          ))
        False -> {
          let call_count = list.length(reducer.tool_order)
          case call_count >= reducer.limits.active_blocks_limit {
            True ->
              Error(error.LimitExceeded(
                limit.ActiveBlocks,
                reducer.limits.active_blocks_limit,
                call_count + 1,
              ))
            False -> {
              // Preserve provider call ID if given, or synthesize a deterministic index ID
              let provider_id = case
                get_field(fc, "id") |> result.try(get_string)
              {
                Ok(id) if id != "" -> Some(id)
                _ -> None
              }
              let raw_id = case provider_id {
                Some(id) -> id
                None -> "call_" <> int.to_string(call_count)
              }
              case list.contains(reducer.seen_call_ids, raw_id) {
                True ->
                  Error(error.Protocol("Duplicate tool call id: " <> raw_id))
                False -> {
                  use call_id <- result.try(ids.call_id(raw_id))
                  let buffer =
                    ToolBuffer(
                      call_id,
                      provider_id,
                      tool_name,
                      args_json,
                      provider_state,
                    )
                  let updated_buffers =
                    dict.insert(reducer.tool_buffers, raw_id, buffer)
                  let updated_order = list.append(reducer.tool_order, [raw_id])
                  let updated_seen =
                    list.append(reducer.seen_call_ids, [raw_id])
                  let updated =
                    Reducer(
                      ..reducer,
                      tool_buffers: updated_buffers,
                      tool_order: updated_order,
                      seen_call_ids: updated_seen,
                      total_argument_bytes: new_total_args,
                      semantic_progress_observed: True,
                    )
                  // Arguments arrive whole; report them as progress, never as
                  // an executable call before the terminal admission.
                  Ok(
                    #(updated, [message.ToolArgumentsDelta(call_id, args_json)]),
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

fn apply_finish_reason(
  reducer: Reducer,
  reason: String,
) -> Result(Reducer, error.Error) {
  let evidence =
    retry_evidence(reducer, stream_types.RequestMayHaveReachedProvider)
  case reason {
    "STOP" -> {
      case reducer.tool_order {
        [] -> {
          let outcome =
            stream_types.StreamFinished(
              stream_types.CompletedText(reducer.text_buffer),
              reducer.usage,
            )
          Ok(Reducer(..reducer, terminal_outcome: Some(outcome)))
        }
        _ -> {
          use calls <- result.try(build_tool_calls(reducer))
          let outcome =
            stream_types.StreamFinished(
              stream_types.CompletedToolCallsWithData(
                reducer.text_buffer,
                calls,
                reducer.response_id,
                json.array(list.reverse(reducer.provider_parts), json.string)
                  |> json.to_string,
                [],
              ),
              reducer.usage,
            )
          Ok(Reducer(..reducer, terminal_outcome: Some(outcome)))
        }
      }
    }
    // `CONTINUATION`: the per-request token budget ran out before the answer
    // finished, which is the output limit for one request.
    "MAX_TOKENS" | "CONTINUATION" -> {
      let calls = build_unvalidated_tool_calls(reducer)
      let outcome =
        stream_types.StreamFinished(
          stream_types.OutputLimited(reducer.text_buffer, calls),
          reducer.usage,
        )
      Ok(Reducer(..reducer, terminal_outcome: Some(outcome)))
    }
    // The safety, recitation, blocklist, sensitive-data and escalation
    // filters (Gemini `FinishReason`).
    "SAFETY"
    | "RECITATION"
    | "BLOCKLIST"
    | "PROHIBITED_CONTENT"
    | "SPII"
    | "IMAGE_SAFETY"
    | "IMAGE_PROHIBITED_CONTENT"
    | "IMAGE_RECITATION"
    | "ESCALATION" -> {
      let outcome =
        stream_types.StreamFailed(
          error.ContentFiltered(error.InOutput, reason),
          evidence,
        )
      Ok(Reducer(..reducer, terminal_outcome: Some(outcome)))
    }
    // Faults the provider names: a malformed or unexpected function call,
    // a tool loop, a missing thought signature, a malformed response, an
    // unsupported language, a missing image, or a restricted account. The
    // reason is known and describes no answer.
    "MALFORMED_FUNCTION_CALL"
    | "UNEXPECTED_TOOL_CALL"
    | "TOO_MANY_TOOL_CALLS"
    | "MISSING_THOUGHT_SIGNATURE"
    | "MALFORMED_RESPONSE"
    | "LANGUAGE"
    | "NO_IMAGE"
    | "IMAGE_OTHER"
    | "PUP_LIMITED_DISABLED" -> {
      let outcome =
        stream_types.StreamFailed(
          error.Provider(
            Some(reason),
            "Google generation stopped with reason: " <> reason,
          ),
          evidence,
        )
      Ok(Reducer(..reducer, terminal_outcome: Some(outcome)))
    }
    // `OTHER` is Gemini's own unknown reason, and any other value was added
    // after this version: the caller decides what it means.
    other -> {
      let calls = build_unvalidated_tool_calls(reducer)
      let outcome =
        stream_types.StreamFinished(
          stream_types.UnrecognizedStop(other, reducer.text_buffer, calls),
          reducer.usage,
        )
      Ok(Reducer(..reducer, terminal_outcome: Some(outcome)))
    }
  }
}

/// Catalog and schema admission belong to the runtime's terminal check, which
/// may report rather than reject.
fn build_tool_calls(
  reducer: Reducer,
) -> Result(List(message.ToolCall), error.Error) {
  list.try_map(reducer.tool_order, fn(raw_id) {
    case dict.get(reducer.tool_buffers, raw_id) {
      Error(Nil) ->
        Error(error.Protocol("Missing tool buffer for ID: " <> raw_id))
      Ok(buf) ->
        Ok(message.ToolCall(
          buf.call_id,
          buf.name,
          buf.arguments,
          buf.provider_id,
          buf.provider_state,
        ))
    }
  })
}

fn build_unvalidated_tool_calls(reducer: Reducer) -> List(message.ToolCall) {
  list.filter_map(reducer.tool_order, fn(raw_id) {
    case dict.get(reducer.tool_buffers, raw_id) {
      Ok(buf) ->
        Ok(message.ToolCall(
          buf.call_id,
          buf.name,
          buf.arguments,
          buf.provider_id,
          buf.provider_state,
        ))
      Error(Nil) -> Error(Nil)
    }
  })
}

// Helpers for walking standard JSON dynamic values.

fn get_field(val: Dynamic, name: String) -> Result(Dynamic, Nil) {
  case decode.run(val, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) -> dict.get(fields, name)
    Error(_) -> Error(Nil)
  }
}

fn get_string(val: Dynamic) -> Result(String, Nil) {
  decode.run(val, decode.string)
  |> result.map_error(fn(_) { Nil })
}

fn get_int(val: Dynamic) -> Result(Int, Nil) {
  decode.run(val, decode.int)
  |> result.map_error(fn(_) { Nil })
}

fn get_list(val: Dynamic) -> Result(List(Dynamic), Nil) {
  decode.run(val, decode.list(decode.dynamic))
  |> result.map_error(fn(_) { Nil })
}

/// Re-encodes only a provider argument value using Gleam's ordinary JSON
/// constructors. This is adapter-local; the wire package exposes no generic
/// dynamic JSON codec.
fn dynamic_json(value: Dynamic) -> Result(json.Json, Nil) {
  case decode.run(value, decode.optional(decode.dynamic)) {
    Ok(None) -> Ok(json.null())
    Ok(Some(non_null)) -> {
      case decode.run(non_null, decode.string) {
        Ok(string_value) -> Ok(json.string(string_value))
        Error(_) ->
          case decode.run(non_null, decode.bool) {
            Ok(bool_value) -> Ok(json.bool(bool_value))
            Error(_) ->
              case decode.run(non_null, decode.int) {
                Ok(int_value) -> Ok(json.int(int_value))
                Error(_) ->
                  case decode.run(non_null, decode.float) {
                    Ok(float_value) -> Ok(json.float(float_value))
                    Error(_) ->
                      case decode.run(non_null, decode.list(decode.dynamic)) {
                        Ok(items) -> {
                          // One pass in order. Appending each element to
                          // the end of a list would copy the list every
                          // time, and this runs in the call's owner on
                          // provider-chosen sizes.
                          use encoded <- result.try(list.try_map(
                            items,
                            dynamic_json,
                          ))
                          Ok(json.array(encoded, fn(item) { item }))
                        }
                        Error(_) ->
                          case
                            decode.run(
                              non_null,
                              decode.dict(decode.string, decode.dynamic),
                            )
                          {
                            Ok(fields) -> {
                              use encoded <- result.try(
                                dict.to_list(fields)
                                |> list.try_map(fn(entry) {
                                  use encoded_value <- result.try(dynamic_json(
                                    entry.1,
                                  ))
                                  Ok(#(entry.0, encoded_value))
                                }),
                              )
                              Ok(json.object(encoded))
                            }
                            Error(_) -> Error(Nil)
                          }
                      }
                  }
              }
          }
      }
    }
    Error(_) -> Error(Nil)
  }
}

// --- quota details -----------------------------------------------------------

/// What the structured details of a Google `RESOURCE_EXHAUSTED` error body
/// say (ADR 0029): whether a violated quota is per-day, which waiting does
/// not refill, and the `RetryInfo` delay. The quota value is not read:
/// proto3 JSON omits a zero limit, so it never arrives as `"0"`. Malformed
/// or missing details say nothing; the message prose is never read.
pub type QuotaDetails {
  QuotaDetails(exhausted: Bool, retry_delay: Option(Duration))
}

pub fn quota_details(body: String) -> QuotaDetails {
  let details =
    json.parse(
      body,
      decode.at(["error", "details"], decode.list(decode.dynamic)),
    )
    |> result.unwrap([])
  let per_day = {
    use id <- decode.field("quotaId", decode.string)
    decode.success(string.contains(id, "PerDay"))
  }
  // Each violation is read on its own, so a malformed one does not hide a
  // per-day one beside it.
  let exhausted =
    typed(
      details,
      "QuotaFailure",
      decode.field("violations", decode.list(decode.dynamic), decode.success),
    )
    |> list.flatten
    |> list.any(fn(violation) { decode.run(violation, per_day) == Ok(True) })
  let retry_delay =
    typed(
      details,
      "RetryInfo",
      decode.field("retryDelay", decode.string, decode.success),
    )
    |> list.find_map(parse_delay)
    |> option.from_result
  QuotaDetails(exhausted, retry_delay)
}

/// The details of type `google.rpc.<name>` that `decoder` reads; others and
/// malformed ones are skipped.
fn typed(
  details: List(Dynamic),
  name: String,
  decoder: decode.Decoder(a),
) -> List(a) {
  list.filter_map(details, fn(detail) {
    case decode.run(detail, decode.at(["@type"], decode.string)) {
      Ok(kind) if kind == "type.googleapis.com/google.rpc." <> name ->
        decode.run(detail, decoder) |> result.replace_error(Nil)
      _ -> Error(Nil)
    }
  })
}

/// A protobuf JSON duration: non-negative decimal seconds ending in `s`,
/// such as `"27s"` or `"1.5s"`.
fn parse_delay(text: String) -> Result(Duration, Nil) {
  use seconds <- result.try(case string.ends_with(text, "s") {
    True -> Ok(string.drop_end(text, 1))
    False -> Error(Nil)
  })
  let #(whole, fraction) = case string.split_once(seconds, ".") {
    Ok(#(whole, fraction)) -> #(whole, fraction)
    Error(Nil) -> #(seconds, "0")
  }
  use whole <- result.try(digits(whole))
  use nanos <- result.try(case string.length(fraction) <= 9 {
    True -> digits(string.pad_end(fraction, 9, "0"))
    False -> Error(Nil)
  })
  Ok(duration.add(duration.seconds(whole), duration.nanoseconds(nanos)))
}

/// A non-empty run of ASCII digits.
fn digits(text: String) -> Result(Int, Nil) {
  case
    text != ""
    && string.to_graphemes(text)
    |> list.all(string.contains("0123456789", _))
  {
    True -> int.parse(text)
    False -> Error(Nil)
  }
}
