//// Input tokens count cached input on every built-in provider, and the
//// cache reads and writes a provider reports are parts of it (ADR 0028).

import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleeunit/should
import http_test_helpers
import llm_wire
import llm_wire/anthropic as anthropic_options
import llm_wire/google as google_options
import llm_wire/internal/adapter
import llm_wire/internal/limits
import llm_wire/internal/sse
import llm_wire/message
import llm_wire/openai as openai_options
import llm_wire/testing
import reading

fn data(text: String) -> sse.ServerSentEvent {
  sse.ServerSentEvent(event: None, data: text)
}

fn named(name: String, text: String) -> sse.ServerSentEvent {
  sse.ServerSentEvent(event: Some(name), data: text)
}

fn usage(
  input: Int,
  output: Int,
  read: Option(Int),
  write: Option(Int),
) -> message.Usage {
  message.Usage(
    input_tokens: input,
    output_tokens: output,
    total_tokens: input + output,
    thought_tokens: None,
    cache_read_tokens: read,
    cache_write_tokens: write,
  )
}

// --- Anthropic -----------------------------------------------------------

fn anthropic_usage(start_usage: String, delta_usage: String) {
  let reducer = reading.anthropic(limits.default())
  let events = [
    named(
      "message_start",
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":"
        <> start_usage
        <> "}}",
    ),
    named(
      "message_delta",
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":"
        <> delta_usage
        <> "}",
    ),
    named("message_stop", "{\"type\":\"message_stop\"}"),
  ]
  let #(reducer, progress) =
    list.fold(events, #(reducer, []), fn(acc, event) {
      let #(reducer, seen) = acc
      let assert Ok(#(reducer, progress)) = reading.step(reducer, event)
      #(reducer, list.append(seen, progress))
    })
  let assert Some(adapter.Text(_)) = reading.terminal(reducer)
  let assert Some(final) = reading.usage(reducer)
  #(progress, final)
}

/// Anthropic counts only uncached input; reads and writes are added to it.
pub fn anthropic_input_adds_cache_reads_and_writes_test() {
  let #(progress, final) =
    anthropic_usage(
      "{\"input_tokens\":10,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":300,\"output_tokens\":1}",
      "{\"output_tokens\":40}",
    )
  let expected = usage(2310, 40, Some(2000), Some(300))
  progress
  |> should.equal([
    message.UsageUpdate(usage(2310, 1, Some(2000), Some(300))),
    message.UsageUpdate(expected),
  ])
  final |> should.equal(expected)
}

pub fn anthropic_zero_cache_counts_are_reported_test() {
  let #(_, final) =
    anthropic_usage(
      "{\"input_tokens\":10,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0,\"output_tokens\":1}",
      "{\"output_tokens\":4}",
    )
  final |> should.equal(usage(10, 4, Some(0), Some(0)))
}

pub fn anthropic_absent_cache_counts_are_none_test() {
  let #(_, final) =
    anthropic_usage(
      "{\"input_tokens\":10,\"output_tokens\":1}",
      "{\"output_tokens\":4}",
    )
  final |> should.equal(usage(10, 4, None, None))
}

/// A message_delta that restates the input and its cache parts replaces the
/// counts from message_start.
pub fn anthropic_delta_cache_counts_replace_the_start_test() {
  let #(_, final) =
    anthropic_usage(
      "{\"input_tokens\":10,\"cache_read_input_tokens\":0,\"output_tokens\":1}",
      "{\"output_tokens\":4,\"input_tokens\":12,\"cache_read_input_tokens\":500,\"cache_creation_input_tokens\":7}",
    )
  final |> should.equal(usage(519, 4, Some(500), Some(7)))
}

fn anthropic_events(
  events: List(sse.ServerSentEvent),
) -> #(List(message.Progress), Option(message.Usage)) {
  let #(reducer, progress) =
    list.fold(
      events,
      #(reading.anthropic(limits.default()), []),
      fn(acc, event) {
        let #(reducer, seen) = acc
        let assert Ok(#(reducer, progress)) = reading.step(reducer, event)
        #(reducer, list.append(seen, progress))
      },
    )
  let assert Some(adapter.Text(_)) = reading.terminal(reducer)
  #(progress, reading.usage(reducer))
}

/// A usage report with a negative cache count is ignored whole, as on every
/// built-in provider: a message_delta's leaves the start's counts standing,
/// and a message_start's leaves no usage.
pub fn anthropic_negative_cache_count_is_not_usage_test() {
  let start = fn(usage) {
    named(
      "message_start",
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":"
        <> usage
        <> "}}",
    )
  }
  let delta = fn(usage) {
    named(
      "message_delta",
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}"
        <> usage
        <> "}",
    )
  }
  let stop = named("message_stop", "{\"type\":\"message_stop\"}")

  let #(progress, final) =
    anthropic_events([
      start(
        "{\"input_tokens\":10,\"cache_read_input_tokens\":5,\"output_tokens\":1}",
      ),
      delta(
        ",\"usage\":{\"output_tokens\":4,\"cache_creation_input_tokens\":-1}",
      ),
      stop,
    ])
  progress |> should.equal([message.UsageUpdate(usage(15, 1, Some(5), None))])
  final |> should.equal(Some(usage(15, 1, Some(5), None)))

  let #(progress, final) =
    anthropic_events([
      start(
        "{\"input_tokens\":10,\"cache_read_input_tokens\":-5,\"output_tokens\":1}",
      ),
      delta(""),
      stop,
    ])
  progress |> should.equal([])
  final |> should.equal(None)

  // After an ignored message_start, a valid delta's output count alone is
  // not usage: its input would read 0, which nobody measured.
  let #(progress, final) =
    anthropic_events([
      start(
        "{\"input_tokens\":10,\"cache_read_input_tokens\":-5,\"output_tokens\":1}",
      ),
      delta(",\"usage\":{\"output_tokens\":4}"),
      stop,
    ])
  progress |> should.equal([])
  final |> should.equal(None)

  // A delta that restates the input is usage on its own.
  let #(progress, final) =
    anthropic_events([
      start(
        "{\"input_tokens\":10,\"cache_read_input_tokens\":-5,\"output_tokens\":1}",
      ),
      delta(",\"usage\":{\"input_tokens\":10,\"output_tokens\":4}"),
      stop,
    ])
  progress |> should.equal([message.UsageUpdate(usage(10, 4, None, None))])
  final |> should.equal(Some(usage(10, 4, None, None)))
}

/// Negative input and output counts are ignored the same way.
pub fn anthropic_negative_counts_are_not_usage_test() {
  let start = fn(usage) {
    named(
      "message_start",
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":"
        <> usage
        <> "}}",
    )
  }
  let delta = fn(usage) {
    named(
      "message_delta",
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":"
        <> usage
        <> "}",
    )
  }
  let stop = named("message_stop", "{\"type\":\"message_stop\"}")
  let valid_start = start("{\"input_tokens\":10,\"output_tokens\":1}")

  list.each(
    [
      "{\"output_tokens\":-4}",
      "{\"output_tokens\":4,\"input_tokens\":-12}",
    ],
    fn(report) {
      let #(progress, final) =
        anthropic_events([valid_start, delta(report), stop])
      progress |> should.equal([message.UsageUpdate(usage(10, 1, None, None))])
      final |> should.equal(Some(usage(10, 1, None, None)))
    },
  )
  list.each(
    [
      "{\"input_tokens\":-10,\"output_tokens\":1}",
      "{\"input_tokens\":10,\"output_tokens\":-1}",
    ],
    fn(report) {
      let #(_, final) = anthropic_events([start(report), delta("{}"), stop])
      final |> should.equal(None)
    },
  )
}

// --- OpenAI --------------------------------------------------------------

fn openai_usage(fields: String) -> List(message.Progress) {
  let assert Ok(#(_, progress)) =
    reading.step(
      reading.openai(limits.default()),
      named(
        "response.completed",
        "{\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":2006,\"output_tokens\":300,\"total_tokens\":2306"
          <> fields
          <> "}}}",
      ),
    )
  progress
}

/// OpenAI's input already includes cached tokens; it reports no writes.
pub fn openai_reports_cached_tokens_as_reads_test() {
  openai_usage(",\"input_tokens_details\":{\"cached_tokens\":1920}")
  |> should.equal([message.UsageUpdate(usage(2006, 300, Some(1920), None))])
  openai_usage(",\"input_tokens_details\":{\"cached_tokens\":0}")
  |> should.equal([message.UsageUpdate(usage(2006, 300, Some(0), None))])
  openai_usage("")
  |> should.equal([message.UsageUpdate(usage(2006, 300, None, None))])
  openai_usage(",\"input_tokens_details\":null")
  |> should.equal([message.UsageUpdate(usage(2006, 300, None, None))])
}

/// The owner of the call drops a report with a negative count, so a reducer
/// that passes the provider's counts on needs no check of its own.
pub fn openai_negative_counts_are_not_usage_test() {
  let reported = fn(input, output, total, cached, thoughts) {
    let assert Ok(prepared) =
      llm_wire.prepare(
        openai_options.new("k") |> openai_options.config,
        llm_wire.request("m", [message.User("q")]),
      )
    let events = [
      "event: response.failed\ndata: {\"response\":{\"id\":\"resp_1\",\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"m\"},\"usage\":{\"input_tokens\":"
      <> input
      <> ",\"output_tokens\":"
      <> output
      <> ",\"total_tokens\":"
      <> total
      <> ",\"input_tokens_details\":{\"cached_tokens\":"
      <> cached
      <> "},\"output_tokens_details\":{\"reasoning_tokens\":"
      <> thoughts
      <> "}}}}\n\n",
    ]
    let assert Error(failure) =
      http_test_helpers.run_reply(prepared, testing.events(events))
    failure.usage
  }
  reported("1", "3", "4", "0", "0")
  |> should.equal(Some(message.Usage(1, 3, 4, Some(0), Some(0), None)))
  reported("-1", "3", "2", "0", "0") |> should.equal(None)
  reported("1", "-3", "-2", "0", "0") |> should.equal(None)
  reported("1", "3", "-2", "0", "0") |> should.equal(None)
  reported("1", "3", "4", "-1", "0") |> should.equal(None)
  reported("1", "3", "4", "0", "-1") |> should.equal(None)
}

// --- Google --------------------------------------------------------------

fn google_usage(fields: String) -> List(message.Progress) {
  let assert Ok(#(_, progress)) =
    reading.step(
      reading.google(limits.default()),
      data(
        "{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Hi\"}]}}],\"usageMetadata\":{\"promptTokenCount\":2006,\"candidatesTokenCount\":300,\"totalTokenCount\":2306"
        <> fields
        <> "}}",
      ),
    )
  progress
}

/// Google's prompt count already includes cached tokens; it reports no
/// writes.
pub fn google_reports_cached_content_as_reads_test() {
  let updates = fn(progress) {
    list.filter(progress, fn(item) {
      case item {
        message.UsageUpdate(_) -> True
        _ -> False
      }
    })
  }
  google_usage(",\"cachedContentTokenCount\":1920")
  |> updates
  |> should.equal([message.UsageUpdate(usage(2006, 300, Some(1920), None))])
  google_usage(",\"cachedContentTokenCount\":0")
  |> updates
  |> should.equal([message.UsageUpdate(usage(2006, 300, Some(0), None))])
  google_usage("")
  |> updates
  |> should.equal([message.UsageUpdate(usage(2006, 300, None, None))])
}

pub fn google_negative_cached_count_is_not_usage_test() {
  google_usage(",\"cachedContentTokenCount\":-1")
  |> list.any(fn(item) {
    case item {
      message.UsageUpdate(_) -> True
      _ -> False
    }
  })
  |> should.be_false
}

// --- Semantic test replies -----------------------------------------------

/// A scripted reply's cache counts survive lowering into each built-in wire
/// and reduction back; a wire without cache writes drops them.
pub fn scripted_cache_usage_round_trips_each_provider_test() {
  let reported = usage(2310, 40, Some(2000), Some(300))
  let reads_only = usage(2310, 40, Some(2000), None)
  list.each(
    [
      #(openai_options.new("key") |> openai_options.config, reads_only),
      #(anthropic_options.new("key") |> anthropic_options.config, reported),
      #(google_options.new("key") |> google_options.config, reads_only),
    ],
    fn(case_) {
      let #(config, expected) = case_
      let assert Ok(prepared) =
        llm_wire.prepare(
          config,
          llm_wire.request("model-x", [message.User("Hi")]),
        )
      http_test_helpers.run_reply(
        prepared,
        testing.text("Hi") |> testing.with_usage(reported),
      )
      |> should.equal(Ok(llm_wire.Answer(Some(expected), "Hi", "Hi")))
    },
  )
}

/// Anthropic's wire reports uncached input, so a scripted usage whose cache
/// parts exceed its input cannot be lowered into it.
pub fn anthropic_refuses_scripted_cache_parts_over_the_input_test() {
  let lower = fn(reported) {
    let done = process.new_subject()
    let worker =
      process.spawn_unlinked(fn() {
        testing.text("Hi")
        |> testing.with_usage(reported)
        |> testing.events_for(message.Anthropic, _)
        process.send(done, Nil)
      })
    let monitor = process.monitor(worker)
    let lowered =
      process.new_selector()
      |> process.select_map(done, fn(_) { True })
      |> process.select_specific_monitor(monitor, fn(_) { False })
      |> process.selector_receive_forever
    process.demonitor_process(monitor)
    lowered
  }
  lower(usage(2300, 40, Some(2000), Some(300))) |> should.be_true
  lower(usage(2299, 40, Some(2000), Some(300))) |> should.be_false
}
