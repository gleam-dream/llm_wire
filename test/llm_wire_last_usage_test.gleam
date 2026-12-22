//// Usage through the public facade: a failure and every other result report
//// the last usage the provider reported, whether it arrived as progress or in
//// the event that ended the response.

import gleam/list
import gleam/option.{type Option, None, Some}
import http_test_helpers
import json/blueprint/codec
import llm_wire
import llm_wire/anthropic
import llm_wire/error
import llm_wire/google
import llm_wire/internal/anthropic as anthropic_reducer
import llm_wire/internal/limits
import llm_wire/internal/sse
import llm_wire/message
import llm_wire/openai
import llm_wire/provider
import llm_wire/testing
import llm_wire/tool

fn failure_in(
  config: llm_wire.Config,
  events: List(String),
) -> llm_wire.Failure {
  failure_of(config, request(), events)
}

fn request() -> llm_wire.Request(String) {
  llm_wire.request("fixture", [message.User("hi")])
}

fn failure_of(
  config: llm_wire.Config,
  request: llm_wire.Request(o),
  events: List(String),
) -> llm_wire.Failure {
  let assert Ok(prepared) = llm_wire.prepare(config, request)
  let assert Error(failure) =
    http_test_helpers.run_reply(prepared, testing.events(events))
  failure
}

fn usage(input: Int, output: Int) -> message.Usage {
  message.Usage(
    input_tokens: input,
    output_tokens: output,
    total_tokens: input + output,
    thought_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
  )
}

// --- Stream owner, through a custom adapter ----------------------------------

const boom = error.Provider(Some("boom"), "mid-stream")

fn scripted(
  progress: List(message.Progress),
  terminal: provider.Terminal,
) -> llm_wire.Failure {
  failure_in(scripted_config(progress, terminal), scripted_events)
}

const scripted_events = ["event: a\ndata: x\n\n", "event: b\ndata: x\n\n"]

/// A provider whose first event reports `progress` and whose second ends the
/// response with `terminal`.
fn scripted_config(
  progress: List(message.Progress),
  terminal: provider.Terminal,
) -> llm_wire.Config {
  provider.new(
    message.Custom("scripted"),
    "https://provider.invalid",
    fn(_request, _tools, _format) { Ok(provider.encoded("/events", "{}")) },
    fn() {
      provider.reducer(
        0,
        fn(seen, _event) {
          Ok(
            #(seen + 1, case seen {
              0 -> progress
              _ -> []
            }),
          )
        },
        fn(seen) {
          case seen {
            2 -> Some(terminal)
            _ -> None
          }
        },
      )
    },
  )
  |> provider.config
}

pub fn usage_in_a_failed_terminal_reaches_the_failure_test() {
  let failure = scripted([], provider.failed(boom, Some(usage(1000, 500))))
  assert failure.error == boom
  assert failure.usage == Some(usage(1000, 500))
}

pub fn usage_in_a_failed_terminal_replaces_an_earlier_update_test() {
  let failure =
    scripted(
      [message.UsageUpdate(usage(1000, 1))],
      provider.failed(boom, Some(usage(1000, 500))),
    )
  assert failure.usage == Some(usage(1000, 500))
}

pub fn an_earlier_update_stands_when_the_failed_terminal_has_no_usage_test() {
  let failure =
    scripted([message.UsageUpdate(usage(1000, 1))], provider.failed(boom, None))
  assert failure.error == boom
  assert failure.usage == Some(usage(1000, 1))
}

/// A response the owner refuses, here for a tool nobody declared, was still
/// generated and counted.
pub fn usage_in_a_terminal_that_fails_admission_reaches_the_failure_test() {
  let call = message.tool_call("call_1", "undeclared", "{}")
  let failure =
    scripted(
      [],
      provider.tool_calls("", [call], None, None, Some(usage(1000, 500))),
    )
  let assert error.Protocol(_) = failure.error
  assert failure.usage == Some(usage(1000, 500))
}

/// The provider finished its answer, and the answer does not decode.
pub fn an_earlier_update_stands_when_the_output_is_invalid_test() {
  let failure =
    scripted_config(
      [message.UsageUpdate(usage(1000, 500))],
      provider.text("not json", None),
    )
    |> failure_of(
      request() |> llm_wire.with_output("count", codec.int()),
      scripted_events,
    )
  let assert error.InvalidOutput("not json", _) = failure.error
  assert failure.usage == Some(usage(1000, 500))
}

// --- Results that are not failures -------------------------------------------

/// The outcome of a provider that reports `usage(1000, 1)` as an update and
/// then ends the response with `terminal`.
fn outcome_after_update(
  terminal: provider.Terminal,
) -> llm_wire.Outcome(String) {
  let config =
    scripted_config([message.UsageUpdate(usage(1000, 1))], terminal)
    |> llm_wire.with_tool_call_checks(tool.ReportInvalidToolCalls)
  let assert Ok(prepared) = llm_wire.prepare(config, request())
  let assert Ok(outcome) =
    http_test_helpers.run_reply(prepared, testing.events(scripted_events))
  outcome
}

pub fn an_earlier_update_stands_on_an_answer_without_usage_test() {
  let assert llm_wire.Answer(text: "Hi", usage: reported, ..) =
    outcome_after_update(provider.text("Hi", None))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_needs_tools_without_usage_test() {
  let call = message.tool_call("call_1", "undeclared", "{}")
  let assert llm_wire.NeedsTools(usage: reported, ..) =
    outcome_after_update(provider.tool_calls("", [call], None, None, None))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_output_limited_without_usage_test() {
  let assert llm_wire.OutputLimited(partial_text: "Hi", usage: reported, ..) =
    outcome_after_update(provider.output_limited("Hi", [], None))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_refused_without_usage_test() {
  let assert llm_wire.Refused(reason: "no", usage: reported) =
    outcome_after_update(provider.refused("no", None))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_unrecognized_stop_without_usage_test() {
  let assert llm_wire.UnrecognizedStop(reason: "new", usage: reported, ..) =
    outcome_after_update(provider.unrecognized_stop("new", "Hi", [], None))
  assert reported == Some(usage(1000, 1))
}

pub fn usage_in_the_terminal_replaces_an_earlier_update_on_an_answer_test() {
  let assert llm_wire.Answer(usage: reported, ..) =
    outcome_after_update(provider.text("Hi", Some(usage(1000, 500))))
  assert reported == Some(usage(1000, 500))
}

// --- OpenAI ------------------------------------------------------------------

fn openai_failed(usage_member: String) -> llm_wire.Failure {
  openai.new("k")
  |> openai.config
  |> failure_in([
    "event: response.failed\ndata: {\"type\":\"response.failed\",\"response\":{\"id\":\"r\",\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"boom\"}"
    <> usage_member
    <> "}}\n\n",
  ])
}

pub fn openai_response_failed_keeps_its_usage_test() {
  let failure =
    openai_failed(
      ",\"usage\":{\"input_tokens\":1000,\"input_tokens_details\":{\"cached_tokens\":200},\"output_tokens\":500,\"output_tokens_details\":{\"reasoning_tokens\":300},\"total_tokens\":1500}",
    )
  assert failure.error == error.Provider(Some("server_error"), "boom")
  assert failure.usage
    == Some(message.Usage(1000, 500, 1500, Some(300), Some(200), None))
}

/// Usage that is absent or unusable never hides the provider's own error.
pub fn openai_response_failed_without_usable_usage_keeps_its_error_test() {
  use member <- list.each([
    "",
    ",\"usage\":null",
    ",\"usage\":{\"input_tokens\":\"many\"}",
    ",\"usage\":{\"input_tokens\":-1,\"output_tokens\":5,\"total_tokens\":4}",
  ])
  let failure = openai_failed(member)
  assert failure.error == error.Provider(Some("server_error"), "boom")
  assert failure.usage == None
}

// --- Anthropic ---------------------------------------------------------------

const anthropic_start_data =
  "{\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"usage\":{\"input_tokens\":1000,\"cache_read_input_tokens\":200,\"output_tokens\":1}}}"

const anthropic_error_data =
  "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}"

fn anthropic_failure(between: List(String)) -> llm_wire.Failure {
  anthropic.new("k")
  |> anthropic.config
  |> failure_in(
    list.flatten([
      ["event: message_start\ndata: " <> anthropic_start_data <> "\n\n"],
      between,
      ["event: error\ndata: " <> anthropic_error_data <> "\n\n"],
    ]),
  )
}

fn anthropic_usage(output: Int) -> Option(message.Usage) {
  Some(message.Usage(1200, output, 1200 + output, None, Some(200), None))
}

pub fn anthropic_error_after_message_start_keeps_the_reported_usage_test() {
  let failure = anthropic_failure([])
  assert failure.error == error.Provider(Some("overloaded_error"), "Overloaded")
  assert failure.usage == anthropic_usage(1)
}

pub fn anthropic_error_after_message_delta_keeps_the_later_usage_test() {
  let failure =
    anthropic_failure([
      "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"output_tokens\":40}}\n\n",
    ])
  assert failure.usage == anthropic_usage(40)
}

/// Without a message_start nothing was reported, so nothing is claimed.
pub fn anthropic_error_before_message_start_has_no_usage_test() {
  let failure =
    anthropic.new("k")
    |> anthropic.config
    |> failure_in(["event: error\ndata: " <> anthropic_error_data <> "\n\n"])
  assert failure.usage == None
}

/// The counts of message_start are partial: they reach the caller only on
/// the failure, never as a usage update of a response still running.
pub fn anthropic_partial_usage_is_not_reported_as_an_update_test() {
  let step = fn(reducer, name, data) {
    let assert Ok(#(reducer, progress)) =
      anthropic_reducer.step(
        reducer,
        sse.ServerSentEvent(event: Some(name), data:, id: None, retry: None),
      )
    assert progress == []
    reducer
  }
  anthropic_reducer.new(limits.default())
  |> step("message_start", anthropic_start_data)
  |> step("error", anthropic_error_data)
}

// --- Google ------------------------------------------------------------------

fn google_failure(events: List(String)) -> llm_wire.Failure {
  google.new("k") |> google.config |> failure_in(events)
}

pub fn google_blocked_prompt_keeps_its_usage_test() {
  let failure =
    google_failure([
      "data: {\"promptFeedback\":{\"blockReason\":\"SAFETY\"},\"usageMetadata\":{\"promptTokenCount\":1000,\"totalTokenCount\":1000}}\n\n",
    ])
  assert failure.error == error.ContentFiltered(error.InPrompt, "SAFETY")
  assert failure.usage == Some(usage(1000, 0))
}

pub fn google_error_after_usage_keeps_the_earlier_usage_test() {
  let failure =
    google_failure([
      "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Hi\"}]}}],\"usageMetadata\":{\"promptTokenCount\":1000,\"candidatesTokenCount\":2,\"totalTokenCount\":1002}}\n\n",
      "data: {\"error\":{\"code\":503,\"message\":\"boom\",\"status\":\"UNAVAILABLE\"}}\n\n",
    ])
  assert failure.error == error.Provider(Some("UNAVAILABLE"), "boom")
  assert failure.usage == Some(usage(1000, 2))
}
