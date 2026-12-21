//// A tool result made of content parts: each built-in provider reads an
//// image inside the result of the call that produced it, in its own
//// tool-result form, and never as a separate message (ADR 0033).

import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit/should
import llm_wire
import llm_wire/anthropic
import llm_wire/cache
import llm_wire/error
import llm_wire/google
import llm_wire/message
import llm_wire/openai

const png = "iVBORw0K"

fn call(id: String) -> message.ToolCall {
  message.tool_call(id, "screenshot", "{}")
}

fn turn(calls: List(message.ToolCall)) -> message.Message {
  message.Assistant(message.AssistantTurn(
    provider: None,
    text: "",
    calls:,
    response_id: None,
    provider_data: None,
  ))
}

fn conversation(results: List(message.Message)) -> List(message.Message) {
  [message.User("What is on the screen?"), turn([call("call_1")]), ..results]
}

fn screenshot() -> message.Message {
  llm_wire.tool_result_parts(call("call_1"), [
    message.TextPart("1024x768"),
    message.InlineImagePart("image/png", png),
  ])
}

fn body(config: llm_wire.Config, messages: List(message.Message)) -> String {
  let assert Ok(prepared) =
    llm_wire.prepare(config, llm_wire.request("model-test", messages))
  llm_wire.request_json(prepared)
}

fn openai_config() -> llm_wire.Config {
  openai.new("test-key") |> openai.config
}

fn anthropic_config() -> llm_wire.Config {
  anthropic.new("test-key") |> anthropic.config
}

fn google_config() -> llm_wire.Config {
  google.new("test-key") |> google.config
}

pub fn openai_sends_the_parts_as_function_call_output_items_test() {
  body(openai_config(), conversation([screenshot()]))
  |> string.contains(
    "{\"type\":\"function_call_output\",\"call_id\":\"call_1\",\"output\":[{\"type\":\"input_text\",\"text\":\"1024x768\"},{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,"
    <> png
    <> "\"}]}",
  )
  |> should.be_true
}

pub fn anthropic_sends_the_parts_as_tool_result_blocks_test() {
  body(anthropic_config(), conversation([screenshot()]))
  |> string.contains(
    "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"call_1\",\"content\":[{\"type\":\"text\",\"text\":\"1024x768\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\""
    <> png
    <> "\"}}]}]}",
  )
  |> should.be_true
}

pub fn google_sends_the_image_as_function_response_parts_test() {
  body(google_config(), conversation([screenshot()]))
  |> string.contains(
    "{\"functionResponse\":{\"name\":\"screenshot\",\"response\":{\"output\":\"1024x768\"},\"parts\":[{\"inlineData\":{\"mimeType\":\"image/png\",\"data\":\""
    <> png
    <> "\"}}]}}",
  )
  |> should.be_true
}

pub fn google_keeps_a_json_object_text_as_the_response_test() {
  let result =
    llm_wire.tool_result_parts(call("call_1"), [
      message.TextPart("{\"width\":1024}"),
      message.InlineImagePart("image/png", png),
    ])
  body(google_config(), conversation([result]))
  |> string.contains("\"response\":{\"width\":1024},\"parts\":[")
  |> should.be_true
}

pub fn google_joins_text_parts_with_a_line_break_test() {
  let result =
    llm_wire.tool_result_parts(call("call_1"), [
      message.TextPart("a"),
      message.InlineImagePart("image/png", png),
      message.TextPart("b"),
    ])
  body(google_config(), conversation([result]))
  |> string.contains("\"response\":{\"output\":\"a\\nb\"}")
  |> should.be_true
}

/// The image stays in the call's result: no provider receives another
/// message for it.
pub fn no_message_is_added_for_the_image_test() {
  let text_only =
    conversation([message.ToolResult("call_1", "1024x768")])
    |> list.length
  let with_parts = conversation([screenshot()]) |> list.length
  should.equal(text_only, with_parts)
  let count = fn(sent: String, needle: String) {
    list.length(string.split(sent, needle)) - 1
  }
  body(anthropic_config(), conversation([screenshot()]))
  |> count("\"role\":\"user\"")
  |> should.equal(2)
  body(google_config(), conversation([screenshot()]))
  |> count("\"role\":\"user\"")
  |> should.equal(2)
  body(openai_config(), conversation([screenshot()]))
  |> count("\"role\":\"user\"")
  |> should.equal(1)
}

pub fn an_image_file_is_sent_as_an_image_test() {
  let as_file =
    llm_wire.tool_result_parts(call("call_1"), [
      message.InlineFilePart("image/png", "screen.png", png),
    ])
  let as_image =
    llm_wire.tool_result_parts(call("call_1"), [
      message.InlineImagePart("image/png", png),
    ])
  list.each([openai_config(), anthropic_config(), google_config()], fn(config) {
    body(config, conversation([as_file]))
    |> should.equal(body(config, conversation([as_image])))
  })
}

pub fn anthropic_refuses_a_file_that_is_not_a_pdf_test() {
  let result =
    llm_wire.tool_result_parts(call("call_1"), [
      message.InlineFilePart("text/csv", "rows.csv", "YSxi"),
    ])
  llm_wire.prepare(
    anthropic_config(),
    llm_wire.request("model-test", conversation([result])),
  )
  |> should.equal(
    Error(error.InvalidRequest(error.FileTypeUnsupported("text/csv"))),
  )
}

pub fn anthropic_and_google_refuse_an_image_url_test() {
  let result =
    llm_wire.tool_result_parts(call("call_1"), [
      message.ImageUrlPart("https://example.test/a.png"),
    ])
  list.each([anthropic_config(), google_config()], fn(config) {
    llm_wire.prepare(
      config,
      llm_wire.request("model-test", conversation([result])),
    )
    |> should.equal(Error(error.InvalidRequest(error.ImageUrlUnsupported)))
  })
}

/// Text and part results mix in one batch and are put in call order.
pub fn results_of_both_forms_pair_with_their_calls_test() {
  let messages = [
    message.User("go"),
    turn([call("call_1"), call("call_2")]),
    llm_wire.tool_result_parts(call("call_2"), [
      message.InlineImagePart("image/png", png),
    ]),
    message.ToolResult("call_1", "clicked"),
  ]
  let sent = body(openai_config(), messages)
  let assert Ok(#(before, after)) = string.split_once(sent, "\"clicked\"")
  string.contains(before, png) |> should.be_false
  string.contains(after, png) |> should.be_true
}

pub fn a_duplicate_part_result_is_refused_test() {
  let messages = conversation([screenshot(), screenshot()])
  llm_wire.prepare(openai_config(), llm_wire.request("model-test", messages))
  |> should.equal(
    Error(error.ToolResultMismatch("call_1", error.DuplicateResult)),
  )
}

pub fn a_part_result_without_a_call_is_refused_test() {
  llm_wire.prepare(
    openai_config(),
    llm_wire.request("model-test", [message.User("hi"), screenshot()]),
  )
  |> should.equal(
    Error(error.ToolResultMismatch("call_1", error.NoPrecedingCalls)),
  )
}

/// A cache breakpoint after a part result marks the tool_result block.
pub fn anthropic_marks_the_tool_result_block_test() {
  let request =
    llm_wire.request("model-test", conversation([screenshot()]))
    |> llm_wire.with_cache_breakpoints([
      cache.CacheBreakpoint(after: 3, ttl: cache.FiveMinutes),
    ])
  let assert Ok(prepared) = llm_wire.prepare(anthropic_config(), request)
  llm_wire.request_json(prepared)
  |> string.contains("\"}}],\"cache_control\":{\"type\":\"ephemeral\"}}]}")
  |> should.be_true
}

pub fn a_part_result_round_trips_through_the_message_codec_test() {
  let stored = screenshot()
  let encoded = json.to_string(message.to_json(stored))
  encoded
  |> should.equal(
    "{\"format\":\"llm_wire.message.v1\",\"role\":\"tool\",\"call_id\":\"call_1\",\"parts\":[{\"type\":\"text\",\"text\":\"1024x768\"},{\"type\":\"inline_image\",\"mime_type\":\"image/png\",\"data\":\""
    <> png
    <> "\"}]}",
  )
  json.parse(encoded, message.decoder()) |> should.equal(Ok(stored))
}

pub fn a_stored_text_result_still_decodes_test() {
  json.parse(
    "{\"format\":\"llm_wire.message.v1\",\"role\":\"tool\",\"call_id\":\"c\",\"content\":\"ok\"}",
    message.decoder(),
  )
  |> should.equal(Ok(message.ToolResult("c", "ok")))
}

pub fn the_helper_uses_the_call_id_test() {
  let assert message.ToolResultParts(call_id: id, parts: [_]) =
    llm_wire.tool_result_parts(call("abc"), [message.TextPart("x")])
  id |> should.equal("abc")
}

pub fn the_byte_helpers_encode_base64_test() {
  message.inline_image(mime_type: "image/png", bytes: <<"abc">>)
  |> should.equal(message.InlineImagePart("image/png", "YWJj"))
  message.inline_file(mime_type: "application/pdf", file_name: "a.pdf", bytes: <<
    "abc",
  >>)
  |> should.equal(message.InlineFilePart("application/pdf", "a.pdf", "YWJj"))
}

pub fn a_result_with_no_parts_is_an_empty_text_result_test() {
  let empty = llm_wire.tool_result_parts(call("call_1"), [])
  let text = llm_wire.tool_result(call("call_1"), "")
  list.each([openai_config(), anthropic_config(), google_config()], fn(config) {
    body(config, conversation([empty]))
    |> should.equal(body(config, conversation([text])))
  })
}

pub fn openai_sends_a_file_inside_the_result_test() {
  let report =
    llm_wire.tool_result_parts(call("call_1"), [
      message.inline_file(
        mime_type: "application/pdf",
        file_name: "q3.pdf",
        bytes: <<"abc">>,
      ),
    ])
  body(openai_config(), conversation([report]))
  |> string.contains(
    "\"output\":[{\"type\":\"input_file\",\"filename\":\"q3.pdf\",\"file_data\":\"data:application/pdf;base64,YWJj\"}]",
  )
  |> should.be_true
}

pub fn google_sends_media_without_text_as_an_empty_output_test() {
  let shot =
    llm_wire.tool_result_parts(call("call_1"), [
      message.InlineImagePart("image/png", png),
    ])
  body(google_config(), conversation([shot]))
  |> string.contains("\"response\":{\"output\":\"\"}")
  |> should.be_true
}
