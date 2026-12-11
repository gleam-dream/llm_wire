//// Anthropic binds a thinking block's signature to the content before it.
//// A later request whose earlier content changed, such as a tool result an
//// application shortened after the turn, is refused with 400 "Invalid
//// `signature` in `thinking` block. The block is bound to a different
//// conversation." A turn sent back after its prefix changed therefore
//// leaves its thinking and redacted thinking blocks out and keeps its text
//// and calls. A turn whose prefix is unchanged, cache marks aside, and a
//// turn stored before turns recorded their prefix send their blocks back as
//// before.

import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import http_test_helpers
import llm_wire
import llm_wire/anthropic
import llm_wire/cache.{CacheBreakpoint, FiveMinutes}
import llm_wire/message
import llm_wire/testing
import tool_fixtures

const model = "claude-sonnet-5-5"

fn config() -> llm_wire.Config {
  anthropic.new("synthetic-key") |> anthropic.config
}

/// A tool-requesting stream: an optional thinking block with its signature,
/// then one `tool_use` block per call, each `#(id, name, arguments)`.
fn tool_stream(
  thinking: option.Option(#(String, String)),
  calls: List(#(String, String, String)),
) -> List(String) {
  let start =
    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_binding\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\""
    <> model
    <> "\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{\"input_tokens\":400,\"output_tokens\":1}}}\n\n"
  let thought = case thinking {
    None -> []
    Some(#(text, signature)) -> [
      "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n",
      "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":"
        <> json.to_string(json.string(text))
        <> "}}\n\n",
      "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":"
        <> json.to_string(json.string(signature))
        <> "}}\n\n",
      "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
    ]
  }
  let uses =
    list.index_map(calls, fn(call, offset) {
      let #(id, name, arguments) = call
      let index = "\"index\":" <> json.to_string(json.int(offset + 1))
      [
        "event: content_block_start\ndata: {\"type\":\"content_block_start\","
          <> index
          <> ",\"content_block\":{\"type\":\"tool_use\",\"id\":"
          <> json.to_string(json.string(id))
          <> ",\"name\":"
          <> json.to_string(json.string(name))
          <> ",\"input\":{}}}\n\n",
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\","
          <> index
          <> ",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":"
          <> json.to_string(json.string(arguments))
          <> "}}\n\n",
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\","
          <> index
          <> "}\n\n",
      ]
    })
    |> list.flatten
  list.flatten([
    [start],
    thought,
    uses,
    [
      "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":90}}\n\n",
      "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    ],
  ])
}

/// The turn Anthropic answers `request` with, as the scripted `stream`.
fn answer(
  request: llm_wire.Request(String),
  stream: List(String),
) -> message.AssistantTurn {
  let assert Ok(prepared) = llm_wire.prepare(config(), request)
  let assert Ok(llm_wire.NeedsTools(turn:, ..)) =
    http_test_helpers.run_reply(prepared, testing.events(stream))
  turn
}

/// Each message of an encoded request, by role, with the `type` of each of
/// its content blocks; string content has none.
fn shape(request: llm_wire.Request(String)) -> List(#(String, List(String))) {
  let assert Ok(prepared) = llm_wire.prepare(config(), request)
  let block = decode.at(["type"], decode.string)
  let decoder =
    decode.field(
      "messages",
      decode.list({
        use role <- decode.field("role", decode.string)
        use content <- decode.field(
          "content",
          decode.one_of(decode.list(block), [decode.success([])]),
        )
        decode.success(#(role, content))
      }),
      decode.success,
    )
  let assert Ok(messages) = json.parse(llm_wire.request_json(prepared), decoder)
  messages
}

// --- A weather round: two calls, one after the other ------------------------

fn weather_request() -> llm_wire.Request(String) {
  llm_wire.request(model, [
    message.User("Weather in Paris, then in Rome?"),
  ])
  |> llm_wire.with_tools([
    tool_fixtures.string_field_tool("get_weather", "city"),
  ])
}

/// The two turns of the round and the calls they made: the first answers
/// the question, the second the question and Paris's weather.
fn weather_round() -> #(
  message.AssistantTurn,
  message.ToolCall,
  message.AssistantTurn,
  message.ToolCall,
) {
  let paris =
    answer(
      weather_request(),
      tool_stream(Some(#("Paris first.", "SIG-PARIS")), [
        #("toolu_paris", "get_weather", "{\"city\":\"Paris\"}"),
      ]),
    )
  let assert [paris_call] = paris.calls
  let rome =
    answer(
      llm_wire.append(weather_request(), [
        message.Assistant(paris),
        llm_wire.tool_result(paris_call, "sunny, 21 C"),
      ]),
      tool_stream(Some(#("Now Rome.", "SIG-ROME")), [
        #("toolu_rome", "get_weather", "{\"city\":\"Rome\"}"),
      ]),
    )
  let assert [rome_call] = rome.calls
  #(paris, paris_call, rome, rome_call)
}

/// The request after the round, with `paris_result` as Paris's result.
fn after_round(paris_result: String) -> llm_wire.Request(String) {
  let #(paris, paris_call, rome, rome_call) = weather_round()
  llm_wire.append(weather_request(), [
    message.Assistant(paris),
    llm_wire.tool_result(paris_call, paris_result),
    message.Assistant(rome),
    llm_wire.tool_result(rome_call, "rain, 14 C"),
  ])
}

/// Unchanged content keeps every thinking block, though the cache marks
/// moved: the first request had none, the second marked Paris's result and
/// the third marks Paris's call and Rome's result.
pub fn an_unchanged_prefix_keeps_thinking_as_cache_marks_move_test() {
  let #(paris, paris_call, _, _) = weather_round()
  let rome =
    answer(
      llm_wire.append(weather_request(), [
        message.Assistant(paris),
        llm_wire.tool_result(paris_call, "sunny, 21 C"),
      ])
        |> llm_wire.with_cache_breakpoints([CacheBreakpoint(3, FiveMinutes)]),
      tool_stream(Some(#("Now Rome.", "SIG-ROME")), [
        #("toolu_rome", "get_weather", "{\"city\":\"Rome\"}"),
      ]),
    )
  let assert [rome_call] = rome.calls
  let next =
    llm_wire.append(weather_request(), [
      message.Assistant(paris),
      llm_wire.tool_result(paris_call, "sunny, 21 C"),
      message.Assistant(rome),
      llm_wire.tool_result(rome_call, "rain, 14 C"),
    ])
    |> llm_wire.with_cache_breakpoints([
      CacheBreakpoint(2, FiveMinutes),
      CacheBreakpoint(5, FiveMinutes),
    ])
  assert shape(next)
    == [
      #("user", []),
      #("assistant", ["thinking", "tool_use"]),
      #("user", ["tool_result"]),
      #("assistant", ["thinking", "tool_use"]),
      #("user", ["tool_result"]),
    ]
  assert shape(after_round("sunny, 21 C")) == shape(next)
}

/// Paris's result is replaced by a stub after Rome's turn: Rome's thinking
/// is bound to the old result and is left out, its call kept. Paris's turn
/// came before the change and keeps its thinking.
pub fn a_changed_earlier_result_drops_later_thinking_test() {
  assert shape(after_round("[elided]"))
    == [
      #("user", []),
      #("assistant", ["thinking", "tool_use"]),
      #("user", ["tool_result"]),
      #("assistant", ["tool_use"]),
      #("user", ["tool_result"]),
    ]
}

/// Rome's turn as stored before turns recorded their prefix: replay data
/// that is only the list of blocks.
fn stored_before_prefixes(
  turn: message.AssistantTurn,
) -> message.AssistantTurn {
  let blocks = [
    "{\"type\":\"thinking\",\"thinking\":\"Now Rome.\",\"signature\":\"SIG-ROME\"}",
    "{\"type\":\"tool_use\",\"id\":\"toolu_rome\",\"name\":\"get_weather\"}",
  ]
  message.AssistantTurn(
    ..turn,
    provider_data: Some(json.to_string(json.array(blocks, json.string))),
  )
}

/// Replay data without a prefix sends its blocks back unchanged, as before,
/// after a round trip through the replay codec, even after a change.
pub fn replay_data_without_a_prefix_is_sent_as_before_test() {
  let #(paris, paris_call, rome, rome_call) = weather_round()
  let old = stored_before_prefixes(rome)
  let assert Ok(stored) =
    json.parse(
      json.to_string(message.turn_replay_to_json(old)),
      message.turn_replay_decoder(old.text, old.calls),
    )
  assert stored == old
  let next =
    llm_wire.append(weather_request(), [
      message.Assistant(paris),
      llm_wire.tool_result(paris_call, "[elided]"),
      message.Assistant(stored),
      llm_wire.tool_result(rome_call, "rain, 14 C"),
    ])
  let assert [_, _, _, #("assistant", rome_blocks), _] = shape(next)
  assert rome_blocks == ["thinking", "tool_use"]
}

// --- The refused request of Fabric's ledger run -------------------------------

fn ledger_request() -> llm_wire.Request(String) {
  llm_wire.request(model, [
    message.User("Reconcile the ledger."),
    message.User("[status 1]"),
  ])
  |> llm_wire.with_tools([
    tool_fixtures.string_field_tool("get_ledger_page", "page"),
    tool_fixtures.string_field_tool("view_note", "text"),
    tool_fixtures.string_field_tool("view_elide", "handle"),
  ])
}

/// Fabric's ledger run, recorded on 2026-12-10 on claude-sonnet-5-5. Its
/// third request differed from the second only in the first page's result,
/// which the application's view had elided to a stub after the second turn,
/// whose thinking Anthropic then refused at `messages.5.content.0`. The
/// request is the same shape here: that turn keeps its three calls, drops
/// its thinking, and the request keeps its cache mark.
pub fn the_ledger_request_leaves_out_the_stale_thinking_test() {
  let first =
    answer(
      ledger_request(),
      tool_stream(None, [
        #("toolu_page1", "get_ledger_page", "{\"page\":\"1\"}"),
      ]),
    )
  let assert [page1] = first.calls
  let page = fn(result) {
    llm_wire.append(ledger_request(), [
      message.Assistant(first),
      llm_wire.tool_result(page1, result),
      message.User("[status 2]"),
    ])
  }
  let second =
    answer(
      page("x1: 120 ledger rows"),
      tool_stream(Some(#("Note it, elide x1, read page 2.", "SIG-LEDGER")), [
        #("toolu_note", "view_note", "{\"text\":\"page 1 read\"}"),
        #("toolu_elide", "view_elide", "{\"handle\":\"x1\"}"),
        #("toolu_page2", "get_ledger_page", "{\"page\":\"2\"}"),
      ]),
    )
  let assert [note, elide, page2] = second.calls
  let third = fn(result) {
    llm_wire.append(page(result), [
      message.Assistant(second),
      llm_wire.tool_result(note, "noted"),
      llm_wire.tool_result(elide, "elided x1"),
      llm_wire.tool_result(page2, "x2: 120 ledger rows"),
      message.User("[status 3]"),
    ])
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(9, FiveMinutes)])
  }
  let calls = ["tool_use", "tool_use", "tool_use"]
  let assert [_, _, _, _, _, #("assistant", kept), ..] =
    shape(third("x1: 120 ledger rows"))
  assert kept == ["thinking", ..calls]
  let assert [_, _, _, _, _, #("assistant", sent), ..] =
    shape(third("[x1 elided]"))
  assert sent == calls
  let assert Ok(prepared) = llm_wire.prepare(config(), third("[x1 elided]"))
  assert string.contains(
    llm_wire.request_json(prepared),
    "\"tool_use_id\":\"toolu_page2\",\"content\":\"x2: 120 ledger rows\",\"cache_control\":{\"type\":\"ephemeral\"}",
  )
}
