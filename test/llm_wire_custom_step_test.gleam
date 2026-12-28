//// What a custom adapter can say about one event.

import gleam/option.{type Option, None, Some}
import http_test_helpers
import llm_wire
import llm_wire/error
import llm_wire/message
import llm_wire/provider
import llm_wire/testing

const boom = error.Provider(Some("boom"), "x")

fn usage(output: Int) -> message.Usage {
  message.Usage(10, output, 10 + output, None, None, None)
}

fn config(
  step: fn(Int, provider.Event) -> provider.Step(Int),
  starts_hosted_tool: fn(provider.Event) -> Bool,
) -> llm_wire.Config {
  provider.new(
    message.Custom("scripted"),
    "https://provider.invalid",
    fn(_, _, _) { Ok(provider.encoded("/events", "{}")) },
    fn() { provider.reducer(0, step, starts_hosted_tool:) },
  )
  |> provider.config
}

const two_events = ["event: a\ndata: x\n\n", "event: b\ndata: x\n\n"]

/// Runs two events; `step` receives how many came before.
fn run(
  step: fn(Int, provider.Event) -> provider.Step(Int),
) -> Result(llm_wire.Outcome(String), llm_wire.Failure) {
  play(testing.events(two_events), step, fn(_) { False })
}

fn play(
  reply: testing.Reply,
  step: fn(Int, provider.Event) -> provider.Step(Int),
  starts_hosted_tool: fn(provider.Event) -> Bool,
) -> Result(llm_wire.Outcome(String), llm_wire.Failure) {
  let assert Ok(prepared) =
    llm_wire.prepare(
      config(step, starts_hosted_tool),
      llm_wire.request("m", [message.User("q")]),
    )
  http_test_helpers.run_reply(prepared, reply)
}

pub fn a_rejected_event_keeps_its_counts_test() {
  let assert Error(failure) =
    run(fn(_, _) { provider.reject(boom, [message.UsageUpdate(usage(5))]) })
  assert failure.error == boom
  assert failure.usage == Some(usage(5))
  assert failure.sent == llm_wire.MaybeSent
}

/// The two ways an error ends a reply differ in what they say was sent.
pub fn an_error_the_provider_ended_with_is_completed_test() {
  let assert Error(failure) =
    run(fn(_, _) { provider.end(provider.failed(boom), None, []) })
  assert failure.error == boom
  assert failure.sent == llm_wire.Completed
}

fn is_first(event: provider.Event) -> Bool {
  event.event == Some("a")
}

/// The step says nothing about the tool, and need not finish, or accept the
/// event, for the tool to count.
pub fn a_hosted_tool_outlives_the_event_that_showed_it_test() {
  let ended = fn(seen, _) {
    case seen {
      0 -> provider.continue(1, [])
      _ -> provider.end(provider.failed(boom), None, [])
    }
  }
  let assert Error(failure) = play(testing.events(two_events), ended, is_first)
  assert failure.error == boom
  assert failure.sent == llm_wire.MaybeSent

  let assert Error(failure) =
    play(
      testing.events(two_events),
      fn(_, _) { provider.reject(boom, []) },
      is_first,
    )
  assert failure.sent == llm_wire.MaybeSent
}

/// The tool decides, and not the way the call ended: the same ending without
/// a tool is `Completed`.
pub fn an_ending_event_can_start_a_hosted_tool_test() {
  let end = fn(_, _) { provider.end(provider.failed(boom), None, []) }
  let sent = fn(starts_hosted_tool) {
    let assert Error(failure) =
      play(testing.events(two_events), end, starts_hosted_tool)
    failure.sent
  }
  assert sent(is_first) == llm_wire.MaybeSent
  assert sent(fn(_) { False }) == llm_wire.Completed
}

fn counted(first: Int, last: Option(Int)) -> Option(message.Usage) {
  let assert Ok(llm_wire.Answer(usage:, ..)) =
    run(fn(seen, _) {
      case seen {
        0 -> provider.continue(1, [message.UsageUpdate(usage(first))])
        // An update in `progress` is older than the final count.
        _ ->
          provider.end(provider.text("Hi"), option.map(last, usage), [
            message.UsageUpdate(usage(first + 1)),
          ])
      }
    })
  usage
}

pub fn the_final_count_is_the_one_reported_test() {
  assert counted(1, Some(50)) == Some(usage(50))
}

/// An ending that says the provider sent no final count keeps the last one.
pub fn an_ending_without_a_count_keeps_the_last_one_test() {
  assert counted(1, None) == Some(usage(2))
}
