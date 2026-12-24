import conversation_fixture
import fake_server
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import http_test_helpers
import json/blueprint/codec
import json/blueprint/number
import json/blueprint/value
import llm_wire
import llm_wire/error
import llm_wire/google as google_options
import llm_wire/internal/adapter
import llm_wire/internal/api
import llm_wire/internal/call
import llm_wire/internal/google
import llm_wire/internal/limits
import llm_wire/internal/sse
import llm_wire/message
import llm_wire/testing
import llm_wire/tool
import tool_fixtures

fn event(data: String) -> sse.ServerSentEvent {
  sse.ServerSentEvent(event: None, data: data, id: None, retry: None)
}

fn google_config(key: String, endpoint: String) -> llm_wire.Config {
  google_options.new(key)
  |> google_options.config
  |> llm_wire.with_endpoint(endpoint)
}

fn loopback_config(port: Int) -> llm_wire.Config {
  google_config("sk-local-google", "http://127.0.0.1:" <> int.to_string(port))
}

fn path(prepared: llm_wire.Prepared(o)) -> String {
  api.path(call.prepared_call(prepared))
}

pub fn google_text_streaming_and_stop_completion_test() {
  let reducer = google.new(limits.default())

  // Chunk 1: text delta + responseId
  let chunk1 =
    "{\"responseId\":\"resp_123\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Hello \"}]}}]}"
  let assert Ok(#(reducer, progress1)) =
    google.step(reducer, event(chunk1)).next
  progress1
  |> should.equal([message.TextDelta(block_id: "0", text: "Hello ")])

  // Chunk 2: text delta + usageMetadata
  let chunk2 =
    "{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"world!\"}]}}],\"usageMetadata\":{\"promptTokenCount\":5,\"candidatesTokenCount\":3,\"totalTokenCount\":8}}"
  let assert Ok(#(reducer, progress2)) =
    google.step(reducer, event(chunk2)).next
  progress2
  |> should.equal([
    message.UsageUpdate(message.Usage(5, 3, 8, None, None, None)),
    message.TextDelta(block_id: "0", text: "world!"),
  ])

  // Chunk 3: finishReason STOP
  let chunk3 =
    "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"role\":\"model\",\"parts\":[]}}]}"
  let assert Ok(#(reducer, progress3)) =
    google.step(reducer, event(chunk3)).next
  progress3
  |> should.equal([])

  // Verify terminal outcome
  google.terminal(reducer)
  |> should.equal(
    Some(adapter.Text(
      "Hello world!",
      Some(message.Usage(5, 3, 8, None, None, None)),
    )),
  )
}

pub fn google_tool_call_buffering_and_completion_test() {
  // The runtime admits calls against declared tools at the terminal.
  let reducer = google.new(limits.default())

  // Tool call chunk with ID
  let chunk1 =
    "{\"responseId\":\"resp_tools\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"calc\",\"args\":{\"x\":42},\"id\":\"call_calc_1\"}}]}}]}"
  let assert Ok(#(reducer, progress1)) =
    google.step(reducer, event(chunk1)).next
  // Argument text is progress; executable calls stay private until terminal.
  progress1
  |> should.equal([message.ToolArgumentsDelta("call_calc_1", "{\"x\":42}")])

  // Finish with STOP
  let chunk2 =
    "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"role\":\"model\",\"parts\":[]}}]}"
  let assert Ok(#(reducer, progress2)) =
    google.step(reducer, event(chunk2)).next
  progress2
  |> should.equal([])

  let expected_call_id = "call_calc_1"
  let expected_tool_name = "calc"
  let expected_call =
    message.ToolCall(
      id: expected_call_id,
      name: expected_tool_name,
      arguments_json: "{\"x\":42}",
      provider_id: Some("call_calc_1"),
      provider_state: None,
    )

  google.terminal(reducer)
  |> should.equal(
    Some(adapter.ToolCalls(
      text: "",
      calls: [expected_call],
      response_id: Some("resp_tools"),
      provider_data: Some(
        encode_parts([
          "{\"functionCall\":{\"args\":{\"x\":42},\"id\":\"call_calc_1\",\"name\":\"calc\"}}",
        ]),
      ),
      usage: None,
    )),
  )
}

pub fn google_tool_call_without_id_synthesizes_deterministic_id_test() {
  // The runtime admits calls against declared tools at the terminal.
  let reducer = google.new(limits.default())

  // Legacy Gemini chunk without 'id' field in functionCall
  let chunk1 =
    "{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"calc\",\"args\":{\"x\":99}}}]}}]}"
  // Argument progress uses the synthesized application call id.
  let assert Ok(#(reducer, [message.ToolArgumentsDelta("call_0", "{\"x\":99}")])) =
    google.step(reducer, event(chunk1)).next

  let chunk2 =
    "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"role\":\"model\",\"parts\":[]}}]}"
  let assert Ok(#(reducer, [])) = google.step(reducer, event(chunk2)).next

  let expected_call_id = "call_0"
  let expected_tool_name = "calc"
  let expected_call =
    message.ToolCall(
      id: expected_call_id,
      name: expected_tool_name,
      arguments_json: "{\"x\":99}",
      provider_id: None,
      provider_state: None,
    )

  google.terminal(reducer)
  |> should.equal(
    Some(adapter.ToolCalls(
      text: "",
      calls: [expected_call],
      response_id: None,
      provider_data: Some(
        encode_parts([
          "{\"functionCall\":{\"args\":{\"x\":99},\"name\":\"calc\"}}",
        ]),
      ),
      usage: None,
    )),
  )
}

pub fn google_tool_call_duplicate_id_fails_test() {
  // The runtime admits calls against declared tools at the terminal.
  let reducer = google.new(limits.default())

  let chunk =
    "{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"calc\",\"args\":{\"x\":1},\"id\":\"dup_id\"}},{\"functionCall\":{\"name\":\"calc\",\"args\":{\"x\":2},\"id\":\"dup_id\"}}]}}]}"
  case google.step(reducer, event(chunk)).next {
    Error(error.Protocol(msg)) ->
      msg
      |> should.equal("Duplicate tool call id: dup_id")
    _ -> should.fail()
  }
}

pub fn google_finish_reason_max_tokens_output_limited_test() {
  let reducer = google.new(limits.default())
  let chunk1 =
    "{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Partial output\"}]}}]}"
  let assert Ok(#(reducer, _)) = google.step(reducer, event(chunk1)).next

  let chunk2 =
    "{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\",\"content\":{\"role\":\"model\",\"parts\":[]}}]}"
  let assert Ok(#(reducer, _)) = google.step(reducer, event(chunk2)).next

  google.terminal(reducer)
  |> should.equal(
    Some(adapter.OutputLimited(
      partial_text: "Partial output",
      partial_calls: [],
      usage: None,
    )),
  )
}

pub fn google_top_level_error_payload_fails_test() {
  let reducer = google.new(limits.default())
  let chunk =
    "{\"error\":{\"code\":400,\"message\":\"API key not valid\",\"status\":\"INVALID_ARGUMENT\"}}"
  let assert Ok(#(reducer, [])) = google.step(reducer, event(chunk)).next

  google.terminal(reducer)
  |> should.equal(
    Some(adapter.Failed(
      error.Provider(
        code: Some("INVALID_ARGUMENT"),
        message: "API key not valid",
      ),
      usage: None,
      effect_unknown: False,
    )),
  )
}

pub fn google_request_encoding_messages_options_and_tools_test() {
  let config =
    google_options.new("test-goog-key")
    |> google_options.with_api_version("v1beta")
    |> google_options.config
    |> llm_wire.with_endpoint("http://127.0.0.1:8080/v1beta")
  let add = tool_fixtures.int_field_tool("add", "amount")

  let request =
    llm_wire.request("gemini-3.8-flash", [
      message.System("You are a helpful calculator assistant."),
      message.User("Add 5"),
    ])
    |> llm_wire.with_tools([add])
    |> llm_wire.with_max_tokens(512)
    |> llm_wire.with_temperature(0.5)
    |> llm_wire.with_top_p(0.9)
    |> llm_wire.with_stop_sequences(["END"])

  let assert Ok(prepared) = llm_wire.prepare(config, request)

  // Check path
  path(prepared)
  |> should.equal(
    "/v1beta/models/gemini-3.8-flash:streamGenerateContent?alt=sse",
  )

  // Check body structure
  let body = llm_wire.request_json(prepared)
  string.contains(
    body,
    "\"systemInstruction\":{\"parts\":[{\"text\":\"You are a helpful calculator assistant.\"}]}",
  )
  |> should.equal(True)
  string.contains(body, "\"role\":\"user\",\"parts\":[{\"text\":\"Add 5\"}]")
  |> should.equal(True)
  string.contains(body, "\"tools\":[{\"functionDeclarations\":[")
  |> should.equal(True)
  string.contains(body, "\"name\":\"add\"")
  |> should.equal(True)
  string.contains(body, "\"generationConfig\":{")
  |> should.equal(True)
  string.contains(body, "\"maxOutputTokens\":512")
  |> should.equal(True)
  string.contains(body, "\"temperature\":0.5")
  |> should.equal(True)
  string.contains(body, "\"topP\":0.9")
  |> should.equal(True)
  string.contains(body, "\"stopSequences\":[\"END\"]")
  |> should.equal(True)
}

pub fn google_function_declaration_uses_json_schema_profile_and_stop_limit_test() {
  let config = google_config("test-key", "http://127.0.0.1:8080")
  let shape =
    tool.new(
      "shape",
      "Shape input",
      tool_fixtures.one_field("values", codec.nullable(codec.list(codec.int()))),
    )
  let request =
    llm_wire.request("gemini-3.8-flash", [message.User("shape")])
    |> llm_wire.with_tools([shape])
    |> llm_wire.with_stop_sequences(["1", "2", "3", "4", "5"])
  let assert Ok(prepared) = llm_wire.prepare(config, request)
  let body = llm_wire.request_json(prepared)
  string.contains(body, "\"parametersJsonSchema\":") |> should.equal(True)
  string.contains(body, "\"parameters\":") |> should.equal(False)
  string.contains(body, "\"additionalProperties\":false")
  |> should.equal(True)
  string.contains(body, "\"anyOf\":") |> should.equal(True)
  string.contains(body, "\"items\":") |> should.equal(True)
  string.contains(body, "\"stopSequences\":[\"1\",\"2\",\"3\",\"4\",\"5\"]")
  |> should.equal(True)

  let six_stops =
    llm_wire.with_stop_sequences(
      llm_wire.request("gemini-3.8-flash", [message.User("shape")]),
      ["1", "2", "3", "4", "5", "6"],
    )
  llm_wire.prepare(config, six_stops)
  |> should.equal(Error(error.InvalidRequest(error.TooManyStopSequences(5))))

  let number_limits = number.limits(64, 64, 64)
  let assert Ok(minimum) = number.parse("1", number_limits)
  let assert Ok(maximum) = number.parse("2", number_limits)
  let range = codec.number_between(minimum, maximum)
  let range_tool =
    tool.new("range", "Range input", tool_fixtures.one_field("value", range))
  let range_request =
    llm_wire.with_tools(
      llm_wire.request("gemini-3.8-flash", [message.User("range")]),
      [range_tool],
    )
  // The typed error names the tool whose schema Google cannot take.
  case llm_wire.prepare(config, range_request) {
    Error(error.UnsupportedSchema(error.ToolInput("range"), _)) ->
      should.be_true(True)
    _ -> should.fail()
  }
}

pub fn google_structured_output_sends_response_json_schema_with_nullable_test() {
  let config = google_config("test-key", "http://127.0.0.1:8080")
  let request = llm_wire.request("gemini-3.8-flash", [message.User("Extract")])

  let valid_codec = tool_fixtures.one_field("count", codec.int())
  let assert Ok(prepared) =
    llm_wire.prepare(
      config,
      request |> llm_wire.with_output("count_shape", valid_codec),
    )
  let body = llm_wire.request_json(prepared)
  string.contains(body, "\"responseMimeType\":\"application/json\"")
  |> should.equal(True)
  // The JSON Schema field: Gemini's OpenAPI `responseSchema` rejects
  // `additionalProperties` (live, 2026-10-04).
  string.contains(body, "\"responseJsonSchema\":{")
  |> should.equal(True)
  string.contains(body, "\"responseSchema\"")
  |> should.equal(False)

  // `codec.nullable` is sent as Blueprint's `anyOf` with `{"type": "null"}`,
  // which `responseJsonSchema` accepted live (2026-10-04, round 7).
  let nullable_codec =
    tool_fixtures.one_field("maybe_note", codec.nullable(codec.string()))
  let assert Ok(prepared) =
    llm_wire.prepare(
      config,
      request |> llm_wire.with_output("note_shape", nullable_codec),
    )
  llm_wire.request_json(prepared)
  |> string.contains(
    "\"maybe_note\":{\"anyOf\":[{\"type\":\"null\"},{\"type\":\"string\"}]}",
  )
  |> should.equal(True)
}

pub fn google_loopback_integration_text_stream_test() {
  use owned_http <- http_test_helpers.with_client
  let assert Ok(server) = fake_server.start()
  process.spawn_unlinked(fn() {
    let assert Ok(socket) = fake_server.accept_connection(server, 2000)
    let assert Ok(_headers) = fake_server.read_request_headers(socket, 2000)

    let chunks = [
      #(
        0,
        bit_array.from_string(
          "data: {\"responseId\":\"resp_stream_test\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Hello \"}]}}]}\n\n",
        ),
      ),
      #(
        0,
        bit_array.from_string(
          "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Google!\"}]}}],\"usageMetadata\":{\"promptTokenCount\":4,\"candidatesTokenCount\":2,\"totalTokenCount\":6}}\n\n",
        ),
      ),
      #(
        0,
        bit_array.from_string(
          "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"role\":\"model\",\"parts\":[]}}]}\n\n",
        ),
      ),
    ]
    let _ = fake_server.send_sse_stream(socket, chunks, True)
    Nil
  })

  let config = loopback_config(server.port)
  let request = llm_wire.request("gemini-3.8-flash", [message.User("hi")])
  let assert Ok(prepared) = llm_wire.prepare(config, request)

  let assert Ok(llm_wire.Answer(text:, usage:, ..)) =
    llm_wire.run(owned_http, prepared)

  text |> should.equal("Hello Google!")
  usage |> should.equal(Some(message.Usage(4, 2, 6, None, None, None)))

  fake_server.stop(server)
}

/// The turn of a scripted Gemini response that calls `calc`, and the body of
/// the next request, which answers that call.
fn tool_round(call_part: String) -> #(message.AssistantTurn, String) {
  let config = google_options.new("sk-local-google") |> google_options.config
  let request =
    llm_wire.request("gemini-3.8-flash", [message.User("double 7")])
    |> llm_wire.with_tools([tool_fixtures.int_field_tool("calc", "x")])
  let assert Ok(prepared) = llm_wire.prepare(config, request)
  let assert Ok(llm_wire.NeedsTools(turn:, ..)) =
    http_test_helpers.run_reply(
      prepared,
      testing.events([
        "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":["
          <> call_part
          <> "]}}]}\n\n",
        "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"role\":\"model\",\"parts\":[]}}]}\n\n",
      ]),
    )
  let assert [call] = turn.calls
  let assert Ok(next) =
    llm_wire.prepare(
      config,
      conversation_fixture.append_results(request, turn, [
        #(call.id, "{\"result\":14}"),
      ]),
    )
  #(turn, llm_wire.request_json(next))
}

pub fn google_tool_round_replays_the_call_and_its_id_test() {
  let #(turn, body) =
    tool_round(
      "{\"functionCall\":{\"name\":\"calc\",\"args\":{\"x\":7},\"id\":\"call_gemini_7\"},\"thoughtSignature\":\"opaque-state\"}",
    )
  let assert [call] = turn.calls
  call.arguments_json |> should.equal("{\"x\":7}")
  string.contains(
    body,
    "\"role\":\"model\",\"parts\":[{\"functionCall\":{\"args\":{\"x\":7},\"id\":\"call_gemini_7\",\"name\":\"calc\"},\"thoughtSignature\":\"opaque-state\"}]",
  )
  |> should.be_true
  string.contains(
    body,
    "\"role\":\"user\",\"parts\":[{\"functionResponse\":{\"name\":\"calc\",\"response\":{\"result\":14},\"id\":\"call_gemini_7\"}}]",
  )
  |> should.be_true
}

pub fn google_missing_provider_id_is_omitted_from_next_request_test() {
  let #(turn, body) =
    tool_round("{\"functionCall\":{\"name\":\"calc\",\"args\":{\"x\":7}}}")
  let assert [call] = turn.calls
  call.id |> should.equal("call_0")
  string.contains(
    body,
    "\"functionCall\":{\"name\":\"calc\",\"args\":{\"x\":7}}",
  )
  |> should.be_true
  string.contains(
    body,
    "\"functionResponse\":{\"name\":\"calc\",\"response\":{\"result\":14}}",
  )
  |> should.be_true
  string.contains(body, "call_0") |> should.be_false
}

/// Preparing a request that replays one signed Gemini call: `arguments` is
/// the text the turn stores, `part` its raw part.
fn replay(
  arguments arguments: String,
  part part: String,
) -> Result(String, error.PrepareError) {
  llm_wire.request("gemini-3.8-flash", [
    message.User("double it"),
    message.Assistant(message.AssistantTurn(
      provider: Some(message.Google),
      text: "",
      calls: [
        message.ToolCall(
          id: "call_1",
          name: "calc",
          arguments_json: arguments,
          provider_id: Some("call_1"),
          provider_state: Some("opaque"),
        ),
      ],
      response_id: None,
      provider_data: Some(encode_parts([part])),
    )),
    message.ToolResult("call_1", "14"),
  ])
  |> llm_wire.prepare(google_options.new("k") |> google_options.config, _)
  |> result.map(llm_wire.request_json)
}

fn signed_part(arguments: String) -> String {
  "{\"functionCall\":{\"args\":"
  <> arguments
  <> ",\"id\":\"call_1\",\"name\":\"calc\"},\"thoughtSignature\":\"opaque\"}"
}

/// A turn may hold the arguments as Gemini wrote them. This version writes
/// them its own way, but it must accept a conversation stored by one that
/// does not.
pub fn google_turn_replays_whatever_way_its_arguments_are_written_test() {
  use arguments <- list.each([
    "{\"x\":1}", "{\"x\": 1}", "{\"b\":1,\"a\":2}", "{\"x\":20.0}",
    "{\"x\":1e2}", "{\"x\":1.0e2}", "{\"x\":-0.0}", "{\"x\":1e60}",
    "{\"x\":1e-7}", "{\"x\":0.0000001}", "{\"x\":1.50}", "{\"x\":1e400}",
    "{\"x\":0.12345678901234567891}", "{\"x\":9007199254740993.0}",
    "{\"x\":123456789012345678901234567890}", "{\"x\":\"\\u00e9\\/\"}",
    "{\"args\":{\"functionCall\":[null,true,{}]}}", "{}", "{ }",
  ])
  let assert Ok(body) = replay(arguments:, part: signed_part(arguments))
  // The signed part goes back unchanged.
  assert string.contains(body, signed_part(arguments))
}

/// The turn's text and its raw part may be written by different rules.
pub fn google_turn_replays_when_its_two_copies_are_written_differently_test() {
  let many = fn(indices) {
    "{"
    <> string.join(
      list.map(indices, fn(i) { "\"k" <> int.to_string(i) <> "\":1" }),
      ",",
    )
    <> "}"
  }
  let indices = list.repeat(Nil, 40) |> list.index_map(fn(_, i) { i })
  use #(arguments, raw) <- list.each([
    #("{\"x\":20}", "{\"x\":20.0}"),
    #("{\"a\":2,\"b\":100}", "{ \"b\": 1e2, \"a\": 2 }"),
    #(many(indices), many(list.reverse(indices))),
  ])
  let assert Ok(body) = replay(arguments:, part: signed_part(raw))
  assert string.contains(body, signed_part(raw))
}

pub fn google_turn_with_another_call_than_its_raw_part_is_refused_test() {
  let arguments = "{\"x\":1}"
  use #(ours, other) <- list.each([
    #("calc", "delete"),
    #("call_1", "call_2"),
    #("opaque", "changed"),
  ])
  let part = signed_part(arguments) |> string.replace(each: ours, with: other)
  let assert Error(error.InvalidRequest(error.InvalidProviderData(_))) =
    replay(arguments:, part:)
}

/// A tool receives the number the model wrote, also one that no float holds,
/// and Gemini gets the same number back in its signed part.
pub fn google_arguments_keep_every_number_test() -> Nil {
  use written <- list.each([
    "9007199254740993.0", "0.12345678901234567891", "1e400", "-1.5e-400",
    "123456789012345678901234567890", "1.00", "1e60",
  ])
  let arguments = "{\"x\":" <> written <> "}"
  let config = google_options.new("k") |> google_options.config
  let x = tool_fixtures.one_field("x", codec.number())
  let request =
    llm_wire.request("gemini-3.8-flash", [message.User("double it")])
    |> llm_wire.with_tools([tool.new("calc", "Fixture tool", x)])
  let assert Ok(prepared) = llm_wire.prepare(config, request)
  let assert Ok(llm_wire.NeedsTools(turn:, ..)) =
    http_test_helpers.run_reply(
      prepared,
      one_part_reply(signed_part(arguments)),
    )
    as written
  let assert [call] = turn.calls
  let assert Ok(expected) = number.from_json_token(written)
  assert tool.decode_arguments(call, x) == Ok(expected) as written
  let assert Some(data) = turn.provider_data
  let assert Ok([part]) = json.parse(data, decode.list(decode.string))
  assert value.parse(part, value.default_limits())
    == value.parse(signed_part(arguments), value.default_limits())
    as written
  let assert Ok(next) =
    llm_wire.request("gemini-3.8-flash", [
      message.User("double it"),
      message.Assistant(turn),
      message.ToolResult("call_1", "14"),
    ])
    |> llm_wire.prepare(config, _)
  assert string.contains(llm_wire.request_json(next), part) as written
}

/// The same, when the call has no signature: the next request then writes the
/// arguments from the turn's text.
pub fn google_unsigned_arguments_keep_every_number_test() -> Nil {
  use written <- list.each(["9007199254740993.0", "1e400"])
  let part =
    "{\"functionCall\":{\"args\":{\"x\":"
    <> written
    <> "},\"id\":\"call_1\",\"name\":\"calc\"}}"
  let config =
    google_options.new("k")
    |> google_options.config
    |> llm_wire.with_tool_call_checks(tool.ReportInvalidToolCalls)
  let request =
    llm_wire.request("gemini-3.8-flash", [message.User("double it")])
    |> llm_wire.with_tools([tool_fixtures.int_field_tool("calc", "x")])
  let assert Ok(prepared) = llm_wire.prepare(config, request)
  let assert Ok(llm_wire.NeedsTools(turn:, ..)) =
    http_test_helpers.run_reply(prepared, one_part_reply(part))
  let assert [call] = turn.calls
  assert value.parse(call.arguments_json, value.default_limits())
    == value.parse("{\"x\":" <> written <> "}", value.default_limits())
    as written
  let assert Ok(next) =
    llm_wire.request("gemini-3.8-flash", [
      message.User("double it"),
      message.Assistant(turn),
      message.ToolResult("call_1", "14"),
    ])
    |> llm_wire.prepare(config, _)
  assert string.contains(
    llm_wire.request_json(next),
    "\"args\":" <> call.arguments_json,
  )
}

/// JSON can write a minus zero. It is the same number as zero.
pub fn google_minus_zero_reaches_the_tool_as_zero_test() -> Nil {
  use written <- list.each(["-0", "-0.0", "-0e5"])
  let assert Ok(prepared) =
    google_options.new("k")
    |> google_options.config
    |> llm_wire.prepare(
      llm_wire.request("gemini-3.8-flash", [message.User("double it")])
      |> llm_wire.with_tools([
        tool.new(
          "calc",
          "Fixture tool",
          tool_fixtures.one_field("x", codec.number()),
        ),
      ]),
    )
  let assert Ok(llm_wire.NeedsTools(turn:, ..)) =
    http_test_helpers.run_reply(
      prepared,
      one_part_reply(signed_part("{\"x\":" <> written <> "}")),
    )
    as written
  let assert [call] = turn.calls
  assert call.arguments_json == "{\"x\":0}" as written
}

/// Which of the two the model meant cannot be known. The tool is declared and a
/// failed check is only reported, so nothing else refuses the reply.
pub fn google_arguments_with_a_repeated_name_are_refused_test() -> Nil {
  let assert Ok(prepared) =
    google_options.new("k")
    |> google_options.config
    |> llm_wire.with_tool_call_checks(tool.ReportInvalidToolCalls)
    |> llm_wire.prepare(
      llm_wire.request("gemini-3.8-flash", [message.User("double it")])
      |> llm_wire.with_tools([tool_fixtures.int_field_tool("calc", "x")]),
    )
  let reply = fn(arguments) {
    http_test_helpers.run_reply(
      prepared,
      one_part_reply(signed_part(arguments)),
    )
  }
  let assert Ok(llm_wire.NeedsTools(..)) = reply("{\"x\":1,\"y\":2}")
  let assert Error(failure) = reply("{\"x\":1,\"x\":2}")
  let assert error.Protocol(_) = failure.error
  Nil
}

/// A tool result is sent as the object it is when it is one, by the same rule
/// as a call's arguments.
pub fn google_tool_result_is_an_object_by_the_same_rule_as_arguments_test() -> Nil {
  let repeated = "{\"x\":1,\"x\":2}"
  use #(content, response) <- list.each([
    #("{\"x\":1e400}", "{\"x\":1e400}"),
    #("[1]", "{\"output\":\"[1]\"}"),
    #(repeated, "{\"output\":" <> json.to_string(json.string(repeated)) <> "}"),
  ])
  let assert Ok(prepared) =
    google_options.new("k")
    |> google_options.config
    |> llm_wire.prepare(
      llm_wire.request("gemini-3.8-flash", [
        message.User("double it"),
        message.Assistant(message.AssistantTurn(
          provider: None,
          text: "",
          calls: [message.tool_call("call_1", "calc", "{}")],
          response_id: None,
          provider_data: None,
        )),
        message.ToolResult("call_1", content),
      ]),
    )
  let body = llm_wire.request_json(prepared)
  assert string.contains(body, "\"response\":" <> response <> "}") as body
}

fn one_part_reply(part: String) -> testing.Reply {
  testing.events([
    "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":["
    <> part
    <> "]}}]}\n\n",
  ])
}

/// A caller appends the turn it received, whatever the call's arguments were.
pub fn google_turn_replays_a_call_with_no_or_null_arguments_test() {
  use args <- list.each(["", "\"args\":null,", "\"args\":{},", "\"args\":[1],"])
  let config =
    google_options.new("k")
    |> google_options.config
    |> llm_wire.with_tool_call_checks(tool.ReportInvalidToolCalls)
  let request =
    llm_wire.request("gemini-3.8-flash", [message.User("double it")])
    |> llm_wire.with_tools([tool_fixtures.int_field_tool("calc", "x")])
  let assert Ok(prepared) = llm_wire.prepare(config, request)
  let assert Ok(llm_wire.NeedsTools(turn:, ..)) =
    http_test_helpers.run_reply(
      prepared,
      testing.events([
        "data: {\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"functionCall\":{"
        <> args
        <> "\"id\":\"call_1\",\"name\":\"calc\"},\"thoughtSignature\":\"opaque\"}]}}]}\n\n",
      ]),
    )
  let assert Ok(_) =
    llm_wire.request("gemini-3.8-flash", [
      message.User("double it"),
      message.Assistant(turn),
      message.ToolResult("call_1", "14"),
    ])
    |> llm_wire.prepare(config, _)
}

pub fn google_turn_with_other_arguments_than_its_raw_part_is_refused_test() {
  use #(arguments, raw) <- list.each([
    #("{\"x\":1}", "{\"x\":2}"),
    #("{\"x\":1}", "{\"x\":\"1\"}"),
    #("{\"x\":1}", "{\"x\":1,\"y\":1}"),
    #("{\"x\":[1,2]}", "{\"x\":[2,1]}"),
    #("{\"x\":1", "{\"x\":1}"),
    // One float holds both of these numbers.
    #("{\"x\":9007199254740992.0}", "{\"x\":9007199254740993.0}"),
  ])
  let assert Error(error.InvalidRequest(error.InvalidProviderData(_))) =
    replay(arguments:, part: signed_part(raw))
}

pub fn google_gemini_thought_signature_is_preserved_in_assistant_data_test() {
  // The runtime admits calls against declared tools at the terminal.
  let reducer = google.new(limits.default())
  let payload =
    "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"calc\",\"id\":\"call_1\",\"args\":{\"x\":1}},\"thoughtSignature\":\"opaque\"}]}}]}"
  let assert Ok(#(reducer, _)) = google.step(reducer, event(payload)).next
  let call_id = "call_1"
  let tool_name = "calc"
  google.terminal(reducer)
  |> should.equal(
    Some(adapter.ToolCalls(
      text: "",
      calls: [
        message.ToolCall(
          id: call_id,
          name: tool_name,
          arguments_json: "{\"x\":1}",
          provider_id: Some("call_1"),
          provider_state: Some("opaque"),
        ),
      ],
      response_id: None,
      provider_data: Some(
        encode_parts([
          "{\"functionCall\":{\"args\":{\"x\":1},\"id\":\"call_1\",\"name\":\"calc\"},\"thoughtSignature\":\"opaque\"}",
        ]),
      ),
      usage: None,
    )),
  )
}

pub fn google_malformed_thought_signature_is_a_typed_protocol_error_test() {
  let reducer = google.new(limits.default())
  let payload =
    "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"thinking\",\"thoughtSignature\":7}]}}]}"
  case google.step(reducer, event(payload)).next {
    Error(error.Protocol(detail)) ->
      detail |> string.contains("thoughtSignature") |> should.be_true
    _ -> should.fail()
  }
}

pub fn google_tool_call_outside_the_name_grammar_is_a_protocol_error_test() {
  // The runtime admits calls against declared tools at the terminal.
  let reducer = google.new(limits.default())
  let chunk =
    "{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"default_api.calc\",\"args\":{\"x\":1},\"id\":\"call_dot\"}}]}}]}"
  case google.step(reducer, event(chunk)).next {
    Error(error.Protocol(detail)) ->
      string.contains(detail, "invalid tool name") |> should.be_true
    _ -> should.fail()
  }
}

fn encode_parts(parts: List(String)) -> String {
  json.array(parts, json.string) |> json.to_string
}
