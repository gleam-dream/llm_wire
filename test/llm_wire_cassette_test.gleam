//// LLM calls use HTTP Gun's sole binary fixture schema and offline client.

import gleam/http
import gleam/http/request as http_request
import gleam/http/response
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit/should
import http_gun
import http_gun/cassette
import http_gun/config as http_config
import http_gun/error as http_error
import http_gun/redaction
import http_gun/testing as http_testing
import http_test_helpers
import llm_wire
import llm_wire/error
import llm_wire/limit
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

fn encoded() -> String {
  cassette.encode(
    http_testing.script([testing.exchange(prepared("Hello"), reply("loaded"))]),
  )
}

/// The HTTP Gun reason of a transport failure; panics on any other outcome.
fn http_reason(
  outcome: Result(llm_wire.Outcome(o), llm_wire.Failure),
) -> #(http_error.Reason, llm_wire.Sent) {
  let assert Error(llm_wire.Failure(error: error.Http(failure), sent:, ..)) =
    outcome
  #(http_error.reason(failure), sent)
}

/// An application that lends a client with a body limit gets that limit for a
/// stream too.
pub fn the_clients_body_limit_ends_a_stream_test() {
  let call = prepared("Hello")
  use client <- http_test_helpers.with_script([
    testing.exchange(call, reply("first")),
    testing.exchange(call, reply("second")),
  ])
  let assert Error(llm_wire.Failure(
    error: error.LimitExceeded(limit.ResponseBodyBytes, 150, observed),
    sent: llm_wire.MaybeSent,
    ..,
  )) = llm_wire.run(http_gun.with_body_limit(client, 150), call)
  assert observed > 150
  llm_wire.run(client, call) |> should.equal(answer("second"))
}

/// Bytes after the provider ended the answer do not take it back.
pub fn the_clients_body_limit_after_the_answer_keeps_it_test() {
  let call = prepared("Hello")
  let answered = [
    "event: response.output_item.added\ndata: {\"output_index\":0,\"item\":{\"id\":\"item\",\"type\":\"message\"}}\n\n",
    "event: response.output_text.delta\ndata: {\"output_index\":0,\"item_id\":\"item\",\"delta\":\"whole\"}\n\n",
    "event: response.output_item.done\ndata: {\"output_index\":0,\"item\":{\"id\":\"item\",\"type\":\"message\"}}\n\n",
    "event: response.completed\ndata: {\"response\":{\"id\":\"r1\",\"status\":\"completed\"}}\n\n",
  ]
  let size = string.length(string.concat(answered))
  let trailing = list.append(answered, [": the provider goes on\n\n"])
  use client <- http_test_helpers.with_script([
    testing.exchange(call, testing.events(trailing)),
    testing.exchange(call, testing.events(trailing)),
  ])
  llm_wire.run(http_gun.with_body_limit(client, size), call)
  |> should.equal(answer("whole"))
  let assert Error(llm_wire.Failure(
    error: error.LimitExceeded(limit.ResponseBodyBytes, _, _),
    ..,
  )) = llm_wire.run(http_gun.with_body_limit(client, size - 1), call)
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

pub fn cassette_construction_rejects_invalid_status_and_bit_arrays_test() {
  let request =
    http_testing.request(testing.exchange(prepared("Hello"), reply("x")))
  http_testing.script([
    http_testing.exchange(
      request,
      http_testing.Respond(
        response.new(99) |> response.set_body([]),
        http_testing.Finished([]),
      ),
    ),
  ])
  |> http_testing.playback(http_config.default())
  |> should.equal(Error(http_gun.InvalidScript(0)))
  http_testing.script([
    http_testing.exchange(
      http_request.set_body(request, <<1:1>>),
      http_testing.Reject(http_error.new(
        http_error.ClientClosed,
        http_error.NotSent,
      )),
    ),
  ])
  |> http_testing.playback(http_config.default())
  |> should.equal(Error(http_gun.InvalidScript(0)))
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
  status.error
  |> should.equal(error.Status(429, None, None, error.WholeBody("busy"), None))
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

pub fn required_schema_fields_and_tags_are_checked_test() {
  let raw = encoded()
  list.each(
    [
      "method",
      "scheme",
      "host",
      "port",
      "path",
      "query",
      "headers",
      "body",
      "text",
      "chunks",
      "lines",
      "status",
      "ending",
      "trailers",
    ],
    fn(field) {
      cassette.parse(
        string.replace(raw, "\"" <> field <> "\":", "\"missing\":"),
        100_000,
      )
      |> should.be_error
    },
  )
  cassette.parse(string.replace(raw, "\"response\"", "\"unknown\""), 100_000)
  |> should.be_error
}

pub fn significant_headers_must_match_and_credentials_are_excluded_test() {
  let call = prepared("Hello")
  let expected = testing.exchange(call, reply("matched"))
  let expected_request = http_testing.request(expected)
  let wrong =
    http_testing.exchange(
      http_request.set_header(expected_request, "openai-project", "significant"),
      http_testing.reply(expected),
    )
  use client <- http_test_helpers.with_script([wrong])
  let assert #(http_error.PlaybackMismatch(_), _) =
    http_reason(llm_wire.run(client, call))
  // Matching is exact for significant headers; excluded credentials don't alter it.
  let key = http_testing.match_key(redaction.default(), _)
  key(expected_request)
  |> should.equal(
    key(http_request.set_header(
      expected_request,
      "authorization",
      "Bearer different",
    )),
  )
  key(expected_request)
  |> should.not_equal(key(
    http_request.Request(..expected_request, method: http.Get),
  ))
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
    error: error.Status(201, _, _, error.WholeBody("created"), _),
    ..,
  )) = llm_wire.run(client, call)
}
