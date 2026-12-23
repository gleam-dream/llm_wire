//// LLM calls use HTTP Gun's sole binary fixture schema and offline client.

import gleam/list
import gleam/option.{None}
import gleeunit/should
import http_gun/error as http_error
import http_test_helpers
import llm_wire
import llm_wire/error
import llm_wire/message
import llm_wire/openai
import llm_wire/testing

fn settings() -> llm_wire.Config {
  openai.new("synthetic-cassette-secret") |> openai.config
}

fn prepared(text: String) -> llm_wire.Prepared(String) {
  let assert Ok(call) =
    llm_wire.prepare(
      settings(),
      llm_wire.request("cassette-model", [llm_wire.user(text)]),
    )
  call
}

fn reply(text: String) -> testing.Reply {
  testing.events([
    "event: response.output_item.added\ndata: {\"output_index\":0,\"item\":{\"id\":\"item\",\"type\":\"message\"}}\n\n",
    "event: response.output_text.delta\ndata: {\"output_index\":0,\"item_id\":\"item\",\"delta\":\""
      <> text
      <> "\"}\n\n",
    "event: response.output_item.done\ndata: {\"output_index\":0,\"item\":{\"id\":\"item\",\"type\":\"message\"}}\n\n",
    "event: response.completed\ndata: {\"response\":{\"id\":\"r1\",\"status\":\"completed\"}}\n\n",
  ])
}

fn answer(text: String) -> Result(llm_wire.Outcome(String), llm_wire.Failure) {
  Ok(llm_wire.Answer(text, text, None))
}

/// The HTTP Gun reason of a transport failure; panics on any other outcome.
fn http_reason(
  outcome: Result(llm_wire.Outcome(o), llm_wire.Failure),
) -> #(http_error.Reason, llm_wire.Sent) {
  let assert Error(llm_wire.Failure(error: error.Http(failure), sent:, ..)) =
    outcome
  #(http_error.reason(failure), sent)
}

pub fn identical_requests_consume_distinct_replies_in_order_test() {
  let call = prepared("Hello")
  use client <- http_test_helpers.with_script([
    testing.exchange(call, reply("first")),
    testing.exchange(call, reply("second")),
  ])
  llm_wire.run(client, call) |> should.equal(answer("first"))
  llm_wire.run(client, call) |> should.equal(answer("second"))
  // Was `initial_retry_evidence()`: nothing reached a provider.
  http_reason(llm_wire.run(client, call))
  |> should.equal(#(http_error.PlaybackExhausted, llm_wire.NotSent))
}

pub fn recorded_status_and_interruption_keep_normal_error_evidence_test() {
  let call = prepared("Hello")
  use client <- http_test_helpers.with_script([
    testing.exchange(
      call,
      testing.http_status(message.Custom("scripted"), 429, "busy"),
    ),
    testing.exchange(call, testing.interrupted(testing.events([]))),
  ])
  let assert Error(status) = llm_wire.run(client, call)
  status.error |> should.equal(error.Status(429, None, None, "busy", None))
  // A finished error response is `Completed` (was response bytes observed).
  status.sent |> should.equal(llm_wire.Completed)
  let assert Error(interrupted) = llm_wire.run(client, call)
  let assert error.Http(failure) = interrupted.error
  http_error.reason(failure)
  |> should.equal(http_error.RequestFailed(http_error.PeerClosed))
  // Was RequestMayHaveReachedProvider without response bytes; byte
  // observation is no longer public, only whether progress streamed.
  interrupted.sent |> should.equal(llm_wire.MaybeSent)
  interrupted.partial_output |> should.be_false
}

pub fn replayed_partial_stream_preserves_interruption_evidence_test() {
  let call = prepared("Hello")
  let chunks = testing.chunks(reply("partial"))
  use client <- http_test_helpers.with_script([
    testing.exchange(
      call,
      testing.interrupted(testing.events(list.take(chunks, 2))),
    ),
  ])
  let assert Error(failure) = llm_wire.run(client, call)
  // Was response bytes and semantic progress observed.
  failure.sent |> should.equal(llm_wire.MaybeSent)
  failure.partial_output |> should.be_true
}

pub fn unexpected_success_statuses_match_the_http_transport_test() {
  let call = prepared("Hello")
  use client <- http_test_helpers.with_script([
    testing.exchange(
      call,
      testing.http_status(message.Custom("scripted"), 201, "created"),
    ),
  ])
  let assert Error(llm_wire.Failure(
    error: error.Status(201, _, _, "created", _),
    ..,
  )) = llm_wire.run(client, call)
}
