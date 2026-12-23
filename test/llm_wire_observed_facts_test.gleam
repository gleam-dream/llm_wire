//// What a caller learns about a call, whatever ended it. Public modules only,
//// so the same file shows today's faults on `main`.

import gleam/list
import gleam/option.{None, Some}
import http_test_helpers
import json/blueprint/codec
import llm_wire
import llm_wire/anthropic
import llm_wire/error
import llm_wire/message
import llm_wire/openai
import llm_wire/testing
import tool_fixtures

fn event(name: String, data: String) -> String {
  "event: " <> name <> "\ndata: " <> data <> "\n\n"
}

const openai_created = "{\"response\":{\"id\":\"r\",\"status\":\"in_progress\"}}"

const openai_done = "{\"response\":{\"id\":\"r\",\"status\":\"completed\"}}"

fn openai_search() -> List(String) {
  [
    event(
      "response.output_item.added",
      "{\"output_index\":0,\"item\":{\"id\":\"ws\",\"type\":\"web_search_call\"}}",
    ),
    event(
      "response.output_item.done",
      "{\"output_index\":0,\"item\":{\"id\":\"ws\"}}",
    ),
  ]
}

fn openai_text() -> List(String) {
  [
    event(
      "response.output_item.added",
      "{\"output_index\":1,\"item\":{\"id\":\"m\",\"type\":\"message\"}}",
    ),
    event(
      "response.output_text.delta",
      "{\"output_index\":1,\"item_id\":\"m\",\"delta\":\"no\"}",
    ),
    event(
      "response.output_item.done",
      "{\"output_index\":1,\"item\":{\"id\":\"m\"}}",
    ),
    event("response.completed", openai_done),
  ]
}

fn openai_undeclared_call() -> List(String) {
  [
    event(
      "response.output_item.added",
      "{\"output_index\":1,\"item\":{\"id\":\"fc\",\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"nope\"}}",
    ),
    event(
      "response.function_call_arguments.done",
      "{\"output_index\":1,\"item_id\":\"fc\",\"arguments\":\"{}\"}",
    ),
    event(
      "response.output_item.done",
      "{\"output_index\":1,\"item\":{\"id\":\"fc\"}}",
    ),
    event("response.completed", openai_done),
  ]
}

fn openai_failed() -> List(String) {
  [
    event(
      "response.failed",
      "{\"response\":{\"id\":\"r\",\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"x\"}}}",
    ),
  ]
}

fn anthropic_start() -> String {
  event(
    "message_start",
    "{\"message\":{\"id\":\"m\",\"usage\":{\"input_tokens\":4000,\"output_tokens\":1}}}",
  )
}

fn anthropic_search() -> List(String) {
  [
    event(
      "content_block_start",
      "{\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"s\",\"name\":\"web_search\"}}",
    ),
    event("content_block_stop", "{\"index\":0}"),
  ]
}

fn anthropic_text() -> List(String) {
  [
    event(
      "content_block_start",
      "{\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    ),
    event(
      "content_block_delta",
      "{\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"no\"}}",
    ),
    event("content_block_stop", "{\"index\":1}"),
    event(
      "message_delta",
      "{\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}",
    ),
    event("message_stop", "{}"),
  ]
}

fn failure(
  config: llm_wire.Config,
  events: List(List(String)),
) -> llm_wire.Failure {
  let request =
    llm_wire.request("m", [message.User("q")])
    |> llm_wire.with_output("n", tool_fixtures.one_field("n", codec.int()))
  let assert Ok(prepared) = llm_wire.prepare(config, request)
  let assert Error(failure) =
    http_test_helpers.run_reply(prepared, testing.events(list.flatten(events)))
  failure
}

fn openai_failure(events: List(List(String))) -> llm_wire.Failure {
  openai.new("k")
  |> openai.config
  |> failure([[event("response.created", openai_created)], ..events])
}

fn anthropic_failure(events: List(List(String))) -> llm_wire.Failure {
  anthropic.new("k")
  |> anthropic.config
  |> failure([[anthropic_start()], ..events])
}

pub fn a_finished_reply_without_a_hosted_tool_is_completed_test() {
  assert openai_failure([openai_failed()]).sent == llm_wire.Completed
  assert openai_failure([openai_text()]).sent == llm_wire.Completed
  assert openai_failure([openai_undeclared_call()]).sent == llm_wire.Completed
  assert anthropic_failure([anthropic_text()]).sent == llm_wire.Completed
}

pub fn a_provider_error_after_a_hosted_tool_may_have_had_an_effect_test() {
  assert openai_failure([openai_search(), openai_failed()]).sent
    == llm_wire.MaybeSent
}

pub fn openai_output_that_does_not_decode_after_a_hosted_tool_test() {
  let failure = openai_failure([openai_search(), openai_text()])
  let assert error.InvalidOutput(..) = failure.error
  assert failure.sent == llm_wire.MaybeSent
}

pub fn an_undeclared_call_after_a_hosted_tool_test() {
  let failure = openai_failure([openai_search(), openai_undeclared_call()])
  let assert error.Protocol(_) = failure.error
  assert failure.sent == llm_wire.MaybeSent
}

pub fn anthropic_output_that_does_not_decode_after_a_hosted_tool_test() {
  let failure = anthropic_failure([anthropic_search(), anthropic_text()])
  let assert error.InvalidOutput(..) = failure.error
  assert failure.sent == llm_wire.MaybeSent
}

pub fn a_reply_without_text_showed_no_partial_output_test() {
  let failure = openai_failure([[event("response.completed", openai_done)]])
  let assert error.InvalidOutput(..) = failure.error
  assert !failure.partial_output
  assert openai_failure([openai_text()]).partial_output
}

/// Counts that cannot be read cost the caller the counts, not the answer.
pub fn malformed_counts_do_not_fail_a_finished_reply_test() {
  let assert Ok(prepared) =
    llm_wire.prepare(
      openai.new("k") |> openai.config,
      llm_wire.request("m", [message.User("q")]),
    )
  let done =
    event(
      "response.completed",
      "{\"response\":{\"id\":\"r\",\"status\":\"completed\",\"usage\":{\"input_tokens\":\"x\"}}}",
    )
  let result =
    http_test_helpers.run_reply(
      prepared,
      testing.events(list.append(list.take(openai_text(), 3), [done])),
    )
  assert result == Ok(llm_wire.Answer("no", "no", None))
}

/// A caller who stops early has read what the prompt cost.
pub fn a_closed_anthropic_stream_has_shown_its_first_counts_test() {
  let assert Ok(prepared) =
    llm_wire.prepare(
      anthropic.new("k") |> anthropic.config,
      llm_wire.request("m", [message.User("q")]),
    )
  let reply =
    testing.events([anthropic_start(), ..list.take(anthropic_text(), 2)])
  use client <- http_test_helpers.with_script([
    testing.exchange(prepared, reply),
  ])
  let assert Ok(stream) = llm_wire.stream(client, prepared)
  let first = llm_wire.next(stream)
  // The scripted reply breaks off by itself, so the call may have ended first.
  let _ = llm_wire.close(stream)
  assert first
    == Ok(
      llm_wire.Progress(
        message.UsageUpdate(message.Usage(4000, 1, 4001, None, None, None)),
      ),
    )
}
