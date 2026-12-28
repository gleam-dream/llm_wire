import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import json/blueprint/number
import json/blueprint/value.{type Value}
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
    text_buffer: String,
    /// Newest first.
    calls: List(message.ToolCall),
    total_text_bytes: Int,
    total_argument_bytes: Int,
    response_id: Option(String),
    provider_parts: List(String),
  )
}

pub fn new(limits: limits.Limits) -> Reducer {
  Reducer(
    limits: limits,
    text_buffer: "",
    calls: [],
    total_text_bytes: 0,
    total_argument_bytes: 0,
    response_id: None,
    provider_parts: [],
  )
}

pub fn step(
  reducer: Reducer,
  event: sse.ServerSentEvent,
) -> adapter.Step(Reducer) {
  case string.trim(event.data) {
    "" -> adapter.continue(reducer, [])
    data -> handle_json_chunk(reducer, data)
  }
}

fn handle_json_chunk(reducer: Reducer, data: String) -> adapter.Step(Reducer) {
  // `EventBytes` already bounds the text.
  case value.parse(data, value.unlimited()) {
    Error(_) ->
      adapter.reject(error.Protocol("Malformed Google response JSON"), [])
    Ok(payload) -> {
      let usage = case reported_usage(payload) {
        Some(usage) -> [message.UsageUpdate(usage)]
        None -> []
      }
      case process_google_payload(reducer, payload) {
        Ok(#(next, progress)) ->
          adapter.Step(list.append(usage, progress), False, next)
        Error(problem) -> adapter.reject(problem, usage)
      }
    }
  }
}

fn process_google_payload(
  reducer: Reducer,
  payload: Value,
) -> Result(#(adapter.Next(Reducer), List(message.Progress)), error.Error) {
  let block_reason =
    get_field(payload, "promptFeedback")
    |> result.try(get_field(_, "blockReason"))
    |> result.try(get_string)
  case get_field(payload, "error"), block_reason {
    Ok(error_obj), _ -> {
      let message =
        get_field(error_obj, "message")
        |> result.try(get_string)
        |> result.unwrap("Unknown Google API error")
      let status =
        get_field(error_obj, "status")
        |> result.try(get_string)
        |> option.from_result
      Ok(#(adapter.Ended(adapter.Failed(error.Provider(status, message))), []))
    }
    Error(Nil), Ok(reason) -> {
      let problem = error.ContentFiltered(error.InPrompt, reason)
      Ok(#(adapter.Ended(adapter.Failed(problem)), []))
    }
    Error(Nil), Error(Nil) -> process_candidates(reducer, payload)
  }
}

fn process_candidates(
  reducer: Reducer,
  payload: Value,
) -> Result(#(adapter.Next(Reducer), List(message.Progress)), error.Error) {
  let response_id =
    get_field(payload, "responseId")
    |> result.try(get_string)
    |> option.from_result
    |> option.or(reducer.response_id)
  let reducer = Reducer(..reducer, response_id:)
  use candidates <- result.try(case get_field(payload, "candidates") {
    // Chunk may contain only usage or metadata without candidates
    Error(Nil) -> Ok([])
    Ok(value) ->
      get_list(value)
      |> result.replace_error(error.Protocol(
        "candidates field must be an array",
      ))
  })
  case candidates {
    [] -> Ok(#(adapter.Continue(reducer), []))
    [candidate, ..] -> {
      use #(reducer, progress) <- result.map(process_candidate_content(
        reducer,
        candidate,
      ))
      case get_field(candidate, "finishReason") |> result.try(get_string) {
        Error(Nil) -> #(adapter.Continue(reducer), progress)
        Ok(reason) -> #(adapter.Ended(ending(reducer, reason)), progress)
      }
    }
  }
}

fn reported_usage(payload: Value) -> Option(message.Usage) {
  counts(
    payload,
    in: "usageMetadata",
    input: "promptTokenCount",
    output: "candidatesTokenCount",
    thoughts: "thoughtsTokenCount",
    cached: "cachedContentTokenCount",
    total: "totalTokenCount",
  )
}

/// The usage in a reply of the Interactions API, which transcription calls.
pub fn interaction_usage(reply: Value) -> Option(message.Usage) {
  counts(
    reply,
    in: "usage",
    input: "total_input_tokens",
    output: "total_output_tokens",
    thoughts: "total_thought_tokens",
    cached: "total_cached_tokens",
    total: "total_tokens",
  )
}

/// Google's APIs name the same counts differently. In each, the output count
/// leaves out the thoughts.
fn counts(
  payload: Value,
  in member: String,
  input input: String,
  output output: String,
  thoughts thoughts: String,
  cached cached: String,
  total total: String,
) -> Option(message.Usage) {
  use meta <- option.then(get_field(payload, member) |> option.from_result)
  // Google leaves out a count that is zero, so an absent candidate or
  // thought count reads as 0; output counts both (ADR 0020).
  let count = fn(name) {
    case get_field(meta, name) {
      Error(Nil) -> Ok(None)
      Ok(value) -> get_int(value) |> result.map(Some)
    }
  }
  case
    get_field(meta, input) |> result.try(get_int),
    count(output),
    count(thoughts),
    count(cached),
    get_field(meta, total) |> result.try(get_int)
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
        True ->
          Some(message.Usage(
            input_tokens: prompt,
            output_tokens: candidates + option.unwrap(thoughts, 0),
            total_tokens: total,
            thought_tokens: thoughts,
            // Cached tokens are part of the prompt count; Google
            // reports no cache writes (ADR 0028).
            cache_read_tokens: cached,
            cache_write_tokens: None,
          ))
        False -> None
      }
    }
    _, _, _, _, _ -> None
  }
}

fn process_candidate_content(
  reducer: Reducer,
  candidate: Value,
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
  part: Value,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  use thought_signature <- result.try(thought_signature(part))
  let with_provider_part =
    Reducer(..reducer, provider_parts: [
      value.to_string(part),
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

fn thought_signature(part: Value) -> Result(Option(String), error.Error) {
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
  part: Value,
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
  fc: Value,
  provider_state: Option(String),
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  use name_str <- result.try(
    get_field(fc, "name")
    |> result.try(get_string)
    |> result.replace_error(error.Protocol("functionCall missing name")),
  )
  use tool_name <- result.try(ids.provider_tool_name(name_str))

  let args_json = case get_field(fc, "args") {
    Ok(args) -> value.to_string(args)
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
          let call_count = list.length(reducer.calls)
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
              case
                list.any(reducer.calls, fn(call) { raw_id == raw_call_id(call) })
              {
                True ->
                  Error(error.Protocol("Duplicate tool call id: " <> raw_id))
                False -> {
                  use call_id <- result.try(ids.call_id(raw_id))
                  let call =
                    message.ToolCall(
                      id: call_id,
                      name: tool_name,
                      arguments_json: args_json,
                      provider_id:,
                      provider_state:,
                    )
                  let updated =
                    Reducer(
                      ..reducer,
                      calls: [call, ..reducer.calls],
                      total_argument_bytes: new_total_args,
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

fn ending(reducer: Reducer, reason: String) -> adapter.Terminal {
  case reason {
    "STOP" -> {
      case reducer.calls {
        [] -> {
          adapter.Text(reducer.text_buffer)
        }
        _ -> {
          adapter.ToolCalls(
            reducer.text_buffer,
            list.reverse(reducer.calls),
            reducer.response_id,
            Some(
              json.array(list.reverse(reducer.provider_parts), json.string)
              |> json.to_string,
            ),
          )
        }
      }
    }
    // `CONTINUATION`: the per-request token budget ran out before the answer
    // finished, which is the output limit for one request.
    "MAX_TOKENS" | "CONTINUATION" -> {
      let calls = list.reverse(reducer.calls)
      adapter.OutputLimited(reducer.text_buffer, calls)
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
      adapter.Failed(error.ContentFiltered(error.InOutput, reason))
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
      adapter.Failed(error.Provider(
        Some(reason),
        "Google generation stopped with reason: " <> reason,
      ))
    }
    // `OTHER` is Gemini's own unknown reason, and any other value was added
    // after this version: the caller decides what it means.
    other -> {
      let calls = list.reverse(reducer.calls)
      adapter.UnrecognizedStop(other, reducer.text_buffer, calls)
    }
  }
}

/// The id Google sent, or the one made for a call it sent without an id.
/// `call.id` is the same id trimmed.
fn raw_call_id(call: message.ToolCall) -> String {
  option.unwrap(call.provider_id, call.id)
}

// Helpers for walking the parsed reply.

fn get_field(of: Value, name: String) -> Result(Value, Nil) {
  case of {
    value.Object(members) -> list.key_find(members, name)
    _ -> Error(Nil)
  }
}

fn get_string(of: Value) -> Result(String, Nil) {
  case of {
    value.String(text) -> Ok(text)
    _ -> Error(Nil)
  }
}

fn get_int(of: Value) -> Result(Int, Nil) {
  case of {
    // No token count has more than 20 digits.
    value.Number(found) -> number.to_int(found, 20) |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
}

fn get_list(of: Value) -> Result(List(Value), Nil) {
  case of {
    value.Array(items) -> Ok(items)
    _ -> Error(Nil)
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
