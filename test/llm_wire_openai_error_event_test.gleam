//// OpenAI's `error` event has two published shapes. Its reference and its SDK's
//// `ResponseErrorEvent` put `code` and `message` at the top level. The stream
//// that its SDK reads, and that callers report, has them inside `error`.
////
//// The cassettes hold one exchange each, written from those publications and
//// not recorded from the live API.

import gleam/list
import gleam/option.{None, Some}
import http_gun
import http_gun/cassette
import http_gun/testing as http_testing
import http_test_helpers
import llm_wire
import llm_wire/error
import llm_wire/openai
import llm_wire/testing

fn replay(name: String) -> llm_wire.Failure {
  let assert Ok(tape) =
    cassette.load("test/cassettes/published/" <> name <> ".json", 100_000)
  let assert Ok(client) =
    http_testing.playback(tape, http_test_helpers.loopback_config())
  let assert Error(failure) = llm_wire.run(client, prepared())
  let assert Ok(verdict) = http_testing.verify(client)
  assert verdict.mismatched == [] && verdict.unused == []
  http_gun.stop(client)
  failure
}

fn prepared() -> llm_wire.Prepared(String) {
  let assert Ok(call) =
    llm_wire.prepare(
      openai.new("replay-placeholder-key") |> openai.config,
      llm_wire.request("gpt-6.2-sol", [llm_wire.user("Say hi.")]),
    )
  call
}

pub fn the_nested_shape_keeps_its_code_and_message_test() {
  let failure = replay("openai-error-event-nested")
  assert failure.error
    == error.Provider(
      Some("server_is_overloaded"),
      "Our servers are currently overloaded. Please try again later.",
    )
  assert failure.sent == llm_wire.Completed
  assert llm_wire.advise(failure).prospect == llm_wire.MayHelp
}

pub fn the_flat_shape_keeps_its_code_and_message_test() {
  let failure = replay("openai-error-event-flat")
  assert failure.error
    == error.Provider(Some("rate_limit_exceeded"), "Rate limit reached.")
  assert failure.sent == llm_wire.Completed
  assert llm_wire.advise(failure).prospect == llm_wire.MayHelp
}

fn event(data: String) -> error.Error {
  let reply = testing.events(["event: error\ndata: " <> data <> "\n\n"])
  let assert Error(failure) = http_test_helpers.run_reply(prepared(), reply)
  failure.error
}

pub fn a_code_may_be_null_or_absent_in_both_shapes_test() {
  list.each(
    [
      "{\"type\":\"error\",\"code\":null,\"message\":\"m\",\"param\":null,\"sequence_number\":1}",
      "{\"type\":\"error\",\"message\":\"m\"}",
      "{\"type\":\"error\",\"sequence_number\":2,\"error\":{\"type\":\"invalid_request_error\",\"code\":null,\"message\":\"m\",\"param\":null}}",
      "{\"type\":\"error\",\"error\":{\"message\":\"m\"}}",
    ],
    fn(data) {
      assert event(data) == error.Provider(None, "m")
    },
  )
}

pub fn an_event_without_a_message_is_malformed_test() {
  list.each(
    [
      "{\"type\":\"error\"}",
      "{\"type\":\"error\",\"code\":\"server_error\"}",
      "{\"type\":\"error\",\"error\":{\"code\":\"server_error\"}}",
      "{\"type\":\"error\",\"message\":7}",
      "not json",
    ],
    fn(data) {
      assert event(data) == error.Protocol("Malformed error event payload")
    },
  )
}
