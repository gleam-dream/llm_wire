//// A provider-reported failure after a provider-hosted tool started leaves
//// that tool's effect unknown, so the call may have done work: its send
//// evidence is MaybeSent. Application tool calls never do this: the
//// application runs them, and only after the call succeeds, so a failure
//// after one is Completed.

import gleam/list
import http_test_helpers
import llm_wire
import llm_wire/anthropic as anthropic_options
import llm_wire/error
import llm_wire/google as google_options
import llm_wire/message
import llm_wire/openai as openai_options
import llm_wire/testing

fn prepared(settings: llm_wire.Config) -> llm_wire.Prepared(String) {
  let assert Ok(call) =
    llm_wire.prepare(
      settings,
      llm_wire.request("fixture", [message.User("search the web")]),
    )
  call
}

fn sent_after(
  settings: llm_wire.Config,
  events: List(String),
) -> llm_wire.Sent {
  let assert Error(failure) =
    http_test_helpers.run_reply(prepared(settings), testing.events(events))
  // The provider reported the failure; the stream itself was well formed.
  let assert True = case failure.error {
    error.Provider(..) | error.ContentFiltered(..) -> True
    _ -> False
  }
  failure.sent
}

// Anthropic.

fn anthropic() -> llm_wire.Config {
  anthropic_options.new("synthetic-hosted-key") |> anthropic_options.config
}

const message_start =
  "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}\n\n"

const hosted_tool_started =
  "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_1\",\"name\":\"web_search\"}}\n\n"

const application_tool_call = [
  "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"lookup\"}}\n\n",
  "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n",
  "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
]

const provider_error =
  "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"failure\"}}\n\n"

/// The failures an Anthropic stream reports: an error event, and a
/// message that stops for a refusal.
fn anthropic_failures() -> List(List(String)) {
  [
    [provider_error],
    [
      "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"},\"usage\":{\"output_tokens\":2}}\n\n",
      "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    ],
  ]
}

pub fn an_error_after_a_hosted_tool_started_may_have_had_effects_test() {
  let assert Error(failure) =
    http_test_helpers.run_reply(
      prepared(anthropic()),
      testing.events([message_start, hosted_tool_started, provider_error]),
    )
  let assert error.Provider(..) = failure.error
  assert failure.sent == llm_wire.MaybeSent
}

pub fn an_error_without_a_hosted_tool_completes_the_response_test() {
  let assert Error(failure) =
    http_test_helpers.run_reply(
      prepared(anthropic()),
      testing.events([message_start, provider_error]),
    )
  let assert error.Provider(..) = failure.error
  assert failure.sent == llm_wire.Completed
}

pub fn anthropic_failures_after_an_application_tool_call_complete_test() {
  list.each(anthropic_failures(), fn(failure) {
    let events = list.flatten([[message_start], application_tool_call, failure])
    assert sent_after(anthropic(), events) == llm_wire.Completed
  })
}

// OpenAI.

fn openai() -> llm_wire.Config {
  openai_options.new("synthetic-hosted-key") |> openai_options.config
}

const openai_created =
  "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\"}}\n\n"

const openai_function_call = [
  "event: response.output_item.added\ndata: {\"output_index\":0,\"item\":{\"id\":\"fc_0\",\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"lookup\"}}\n\n",
  "event: response.function_call_arguments.delta\ndata: {\"output_index\":0,\"item_id\":\"fc_0\",\"delta\":\"{}\"}\n\n",
  "event: response.function_call_arguments.done\ndata: {\"output_index\":0,\"item_id\":\"fc_0\",\"arguments\":\"{}\"}\n\n",
  "event: response.output_item.done\ndata: {\"output_index\":0,\"item\":{\"id\":\"fc_0\"}}\n\n",
]

const openai_hosted_tool = [
  "event: response.output_item.added\ndata: {\"output_index\":0,\"item\":{\"id\":\"ws_0\",\"type\":\"web_search_call\",\"status\":\"in_progress\"}}\n\n",
  "event: response.output_item.done\ndata: {\"output_index\":0,\"item\":{\"id\":\"ws_0\"}}\n\n",
]

fn openai_terminal(name: String, status: String, details: String) -> String {
  "event: "
  <> name
  <> "\ndata: {\"type\":\""
  <> name
  <> "\",\"response\":{\"id\":\"resp_1\",\"status\":\""
  <> status
  <> "\",\"error\":{\"code\":\"server_error\",\"message\":\"failure\"},\"incomplete_details\":"
  <> details
  <> "}}\n\n"
}

/// Every way an OpenAI stream reports a failure: an error event,
/// `response.failed`, a completed response whose status is failed or
/// cancelled, and an incomplete response the content filter stopped.
fn openai_failures() -> List(String) {
  [
    "event: error\ndata: {\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"failure\"}}\n\n",
    openai_terminal("response.failed", "failed", "null"),
    openai_terminal("response.completed", "failed", "null"),
    openai_terminal("response.completed", "cancelled", "null"),
    openai_terminal(
      "response.incomplete",
      "incomplete",
      "{\"reason\":\"content_filter\"}",
    ),
  ]
}

pub fn openai_failures_after_an_application_tool_call_complete_test() {
  list.each(openai_failures(), fn(failure) {
    let events =
      list.flatten([[openai_created], openai_function_call, [failure]])
    assert sent_after(openai(), events) == llm_wire.Completed
  })
}

pub fn openai_failures_after_a_hosted_tool_started_may_have_had_effects_test() {
  list.each(openai_failures(), fn(failure) {
    let events = list.flatten([[openai_created], openai_hosted_tool, [failure]])
    assert sent_after(openai(), events) == llm_wire.MaybeSent
  })
}

// Google. The Gemini reducer recognises no provider-hosted tool.

fn google() -> llm_wire.Config {
  google_options.new("synthetic-hosted-key") |> google_options.config
}

const google_function_call =
  "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"lookup\",\"args\":{},\"id\":\"call_1\"}}]}}]}\n\n"

/// Every way a Gemini stream reports a failure: an error object, a blocked
/// prompt, a filter finish reason, and a finish reason that names a fault.
fn google_failures() -> List(String) {
  [
    "data: {\"error\":{\"code\":500,\"message\":\"failure\",\"status\":\"INTERNAL\"}}\n\n",
    "data: {\"promptFeedback\":{\"blockReason\":\"SAFETY\"}}\n\n",
    "data: {\"candidates\":[{\"finishReason\":\"SAFETY\"}]}\n\n",
    "data: {\"candidates\":[{\"finishReason\":\"MALFORMED_FUNCTION_CALL\"}]}\n\n",
  ]
}

pub fn google_failures_after_an_application_tool_call_complete_test() {
  list.each(google_failures(), fn(failure) {
    assert sent_after(google(), [google_function_call, failure])
      == llm_wire.Completed
  })
}
