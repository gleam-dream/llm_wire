//// Usage through the public facade: a failure and every other result report
//// the last usage the provider reported, whether it arrived as progress or in
//// the event that ended the response.

import gleam/list
import gleam/option.{type Option, None, Some}
import http_test_helpers
import json/blueprint/codec
import json/blueprint/value
import llm_wire
import llm_wire/anthropic
import llm_wire/classify
import llm_wire/classify/question
import llm_wire/error
import llm_wire/google
import llm_wire/internal/config
import llm_wire/internal/limits
import llm_wire/internal/owner
import llm_wire/internal/stream_types
import llm_wire/limit
import llm_wire/message
import llm_wire/openai
import llm_wire/provider
import llm_wire/testing
import llm_wire/tool
import owner_provider_helper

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

fn failed() -> provider.Terminal {
  provider.failed(Some("boom"), "mid-stream")
}

fn scripted(
  progress: List(message.Progress),
  terminal: provider.Terminal,
) -> llm_wire.Failure {
  failure_in(scripted_config(progress, terminal), scripted_events)
}

/// The event that ends the response carries `usage(1000, 500)`.
fn counted(
  progress: List(message.Progress),
  terminal: provider.Terminal,
) -> llm_wire.Failure {
  ending_config(progress, terminal, [message.UsageUpdate(usage(1000, 500))])
  |> failure_in(scripted_events)
}

const scripted_events = ["event: a\ndata: x\n\n", "event: b\ndata: x\n\n"]

/// A provider whose first event reports `progress` and whose second ends the
/// response with `terminal`.
fn scripted_config(
  progress: List(message.Progress),
  terminal: provider.Terminal,
) -> llm_wire.Config {
  ending_config(progress, terminal, [])
}

fn ending_config(
  progress: List(message.Progress),
  terminal: provider.Terminal,
  last: List(message.Progress),
) -> llm_wire.Config {
  provider.new(
    message.Custom("scripted"),
    "https://provider.invalid",
    fn(_request, _tools, _format) { Ok(provider.encoded("/events", "{}")) },
    fn() {
      provider.reducer(
        0,
        fn(seen, _event) {
          case seen {
            0 -> provider.continue(1, progress)
            _ -> provider.end(terminal, None, last)
          }
        },
        starts_hosted_tool: fn(_) { False },
      )
    },
  )
  |> provider.config
}

pub fn usage_in_a_failed_terminal_reaches_the_failure_test() {
  let failure = counted([], failed())
  assert failure.error == boom
  assert failure.usage == Some(usage(1000, 500))
}

pub fn usage_in_a_failed_terminal_replaces_an_earlier_update_test() {
  let failure = counted([message.UsageUpdate(usage(1000, 1))], failed())
  assert failure.usage == Some(usage(1000, 500))
}

pub fn an_earlier_update_stands_when_the_failed_terminal_has_no_usage_test() {
  let failure = scripted([message.UsageUpdate(usage(1000, 1))], failed())
  assert failure.error == boom
  assert failure.usage == Some(usage(1000, 1))
}

/// A response the owner refuses, here for a tool nobody declared, was still
/// generated and counted.
pub fn usage_in_a_terminal_that_fails_admission_reaches_the_failure_test() {
  let call = message.tool_call("call_1", "undeclared", "{}")
  let failure = counted([], provider.tool_calls("", [call], None, None))
  let assert error.Protocol(_) = failure.error
  assert failure.usage == Some(usage(1000, 500))
}

/// The provider finished its answer, and the answer does not decode.
pub fn an_earlier_update_stands_when_the_output_is_invalid_test() {
  let failure =
    scripted_config(
      [message.UsageUpdate(usage(1000, 500))],
      provider.text("not json"),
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
  outcome_of(scripted_config([message.UsageUpdate(usage(1000, 1))], terminal))
}

fn outcome_of(config: llm_wire.Config) -> llm_wire.Outcome(String) {
  let config =
    config
    |> llm_wire.with_tool_call_checks(tool.ReportInvalidToolCalls)
  let assert Ok(prepared) = llm_wire.prepare(config, request())
  let assert Ok(outcome) =
    http_test_helpers.run_reply(prepared, testing.events(scripted_events))
  outcome
}

pub fn every_ending_gives_its_usage_without_a_match_test() {
  let call = message.tool_call("call_1", "undeclared", "{}")
  use ending <- list.each([
    provider.text("Hi"),
    provider.tool_calls("", [call], None, None),
    provider.output_limited("Hi", []),
    provider.refused("no"),
    provider.unrecognized_stop("paused", "Hi", []),
  ])
  let outcome = outcome_after_update(ending)
  assert outcome.usage == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_an_answer_without_usage_test() {
  let assert llm_wire.Answer(text: "Hi", usage: reported, ..) =
    outcome_after_update(provider.text("Hi"))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_needs_tools_without_usage_test() {
  let call = message.tool_call("call_1", "undeclared", "{}")
  let assert llm_wire.NeedsTools(usage: reported, ..) =
    outcome_after_update(provider.tool_calls("", [call], None, None))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_output_limited_without_usage_test() {
  let assert llm_wire.OutputLimited(partial_text: "Hi", usage: reported, ..) =
    outcome_after_update(provider.output_limited("Hi", []))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_refused_without_usage_test() {
  let assert llm_wire.Refused(reason: "no", usage: reported) =
    outcome_after_update(provider.refused("no"))
  assert reported == Some(usage(1000, 1))
}

pub fn an_earlier_update_stands_on_unrecognized_stop_without_usage_test() {
  let assert llm_wire.UnrecognizedStop(reason: "new", usage: reported, ..) =
    outcome_after_update(provider.unrecognized_stop("new", "Hi", []))
  assert reported == Some(usage(1000, 1))
}

pub fn usage_in_the_terminal_replaces_an_earlier_update_on_an_answer_test() {
  let assert llm_wire.Answer(usage: reported, ..) =
    outcome_of(
      ending_config([message.UsageUpdate(usage(1000, 1))], provider.text("Hi"), [
        message.UsageUpdate(usage(1000, 500)),
      ]),
    )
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

const anthropic_text_events = [
  "event: message_start\ndata: " <> anthropic_start_data <> "\n\n",
  "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
  "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello there\"}}\n\n",
]

fn anthropic_config() -> llm_wire.Config {
  anthropic.new("k") |> anthropic.config
}

/// However the stream breaks off, the tokens counted at its start were spent.
pub fn an_anthropic_stream_that_breaks_off_keeps_its_usage_test() {
  let fails = fn(config, reply) {
    let assert Ok(prepared) = llm_wire.prepare(config, request())
    let assert Error(failure) = http_test_helpers.run_reply(prepared, reply)
    assert failure.usage == anthropic_usage(1)
    failure.error
  }
  let events = testing.events(anthropic_text_events)
  let assert error.Http(_) =
    fails(anthropic_config(), testing.interrupted(events))
  let assert error.Protocol(_) = fails(anthropic_config(), events)
  let assert error.Protocol(_) =
    fails(
      anthropic_config(),
      testing.events(
        list.append(anthropic_text_events, [
          "event: content_block_delta\ndata: {\n\n",
        ]),
      ),
    )
  let assert error.LimitExceeded(limit.TextBytesPerBlock, _, _) =
    fails(
      anthropic_config() |> llm_wire.with_limit(limit.TextBytesPerBlock, 4),
      events,
    )
}

// --- Usage in an event that is refused ---------------------------------------

pub fn openai_usage_in_a_refused_ending_reaches_the_failure_test() {
  let failure =
    openai.new("k")
    |> openai.config
    |> failure_in([
      "event: response.output_item.added\ndata: {\"output_index\":0,\"item\":{\"id\":\"i\",\"type\":\"message\"}}\n\n",
      "event: response.completed\ndata: {\"response\":{\"id\":\"r\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1000,\"output_tokens\":5,\"total_tokens\":1005}}}\n\n",
    ])
  let assert error.Protocol(_) = failure.error
  assert failure.usage == Some(usage(1000, 5))
}

pub fn google_usage_beside_a_refused_part_reaches_the_failure_test() {
  let failure =
    google_failure([
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hi\",\"thoughtSignature\":7}]}}],\"usageMetadata\":{\"promptTokenCount\":1000,\"candidatesTokenCount\":2,\"totalTokenCount\":1002}}\n\n",
    ])
  let assert error.Protocol(_) = failure.error
  assert failure.usage == Some(usage(1000, 2))
}

/// Nobody read, and the queue has room for one item. The next read gets the
/// newest counts, and the failure carries them too.
pub fn a_slow_reader_gets_the_newest_counts_first_test() {
  let assert Ok(stream) =
    owner_provider_helper.start_anthropic_stream_with_tools(
      limits.default() |> limits.set(limit.QueueCount, 1),
      config.default_timeouts(),
      owner.TransportPort(fn() { Nil }, fn() { Nil }, fn() { Nil }),
      [],
    )
  list.each(anthropic_text_events, fn(event) {
    owner.feed_chunk(stream, <<event:utf8>>)
  })
  owner.feed_chunk(stream, <<
    "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"output_tokens\":50}}\n\n":utf8,
  >>)
  owner.feed_chunk(stream, <<
    "event: error\ndata: ":utf8,
    anthropic_error_data:utf8,
    "\n\n":utf8,
  >>)
  let assert Ok(stream_types.NextProgress(message.UsageUpdate(shown))) =
    owner.next(stream, Some(1000))
  assert Some(shown) == anthropic_usage(50)
  let assert Ok(stream_types.NextProgress(message.TextDelta(..))) =
    owner.next(stream, Some(1000))
  let assert Ok(stream_types.StreamTerminal(outcome, reported)) =
    owner.next(stream, Some(1000))
  let assert stream_types.StreamFailed(error.Provider(..), _) = outcome
  assert reported.usage == anthropic_usage(50)
}

/// The caller stops waiting; the counts so far come with the timeout.
pub fn a_timeout_keeps_the_usage_reported_so_far_test() {
  let assert Ok(stream) =
    owner_provider_helper.start_anthropic_stream_with_tools(
      limits.default(),
      config.Timeouts(whole_call: 200, first_token: None, idle_gap: None),
      owner.TransportPort(fn() { Nil }, fn() { Nil }, fn() { Nil }),
      [],
    )
  let assert [start, ..] = anthropic_text_events
  owner.feed_chunk(stream, <<start:utf8>>)
  let assert Ok(stream_types.NextProgress(message.UsageUpdate(_))) =
    owner.next(stream, Some(2000))
  let assert Ok(stream_types.StreamTerminal(outcome, reported)) =
    owner.next(stream, Some(2000))
  let assert stream_types.StreamFailed(
    error.DeadlineExceeded(error.WholeCall),
    _,
  ) = outcome
  assert reported.usage == anthropic_usage(1)
}

// --- Classification ----------------------------------------------------------

/// The reply arrived and was counted; its answers fit no question.
pub fn a_classification_with_unusable_answers_keeps_its_usage_test() {
  let assert Ok(call) =
    classify.prepare(
      classify.typesafe(),
      classify.config(fn() { "k" }),
      classify.request(
        "m",
        value.String("s"),
        question.ask("c", question.noul(value.String("q"), None)),
      ),
    )
  use client <- http_test_helpers.with_script([
    testing.classification_exchange(
      call,
      testing.classification_response(
        "{\"model\":\"m\",\"answers\":{\"other\":{\"type\":\"noul\",\"noul\":0.9}},\"usage\":{\"input_tokens\":12,\"output_tokens\":8}}",
      ),
    ),
  ])
  let assert Error(failure) = classify.run(client, call)
  let assert error.Protocol(_) = failure.error
  assert failure.usage == Some(usage(12, 8))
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
