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
) -> llm_wire.Config {
  provider.new(
    message.Custom("scripted"),
    "https://provider.invalid",
    fn(_, _, _) { Ok(provider.encoded("/events", "{}")) },
    fn() { provider.reducer(0, step) },
  )
  |> provider.config
}

/// Runs two events; `step` receives how many came before.
fn run(
  step: fn(Int, provider.Event) -> provider.Step(Int),
) -> Result(llm_wire.Outcome(String), llm_wire.Failure) {
  let assert Ok(prepared) =
    llm_wire.prepare(config(step), llm_wire.request("m", [message.User("q")]))
  http_test_helpers.run_reply(
    prepared,
    testing.events(["event: a\ndata: x\n\n", "event: b\ndata: x\n\n"]),
  )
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
    run(fn(_, _) { provider.end(provider.failed(boom), []) })
  assert failure.error == boom
  assert failure.sent == llm_wire.Completed
}

pub fn a_hosted_tool_outlives_the_event_that_showed_it_test() {
  let assert Error(failure) =
    run(fn(seen, _) {
      case seen {
        0 -> provider.continue(1, []) |> provider.hosted_tool_started
        _ -> provider.end(provider.failed(boom), [])
      }
    })
  assert failure.sent == llm_wire.MaybeSent
}

fn counted(first: Int, last: Option(Int)) -> Option(message.Usage) {
  let assert Ok(llm_wire.Answer(usage:, ..)) =
    run(fn(seen, _) {
      case seen, last {
        0, _ -> provider.continue(1, [message.UsageUpdate(usage(first))])
        _, None -> provider.end(provider.text("Hi"), [])
        _, Some(last) ->
          provider.end(provider.text("Hi"), [message.UsageUpdate(usage(last))])
      }
    })
  usage
}

/// The compiler cannot tell an author that the final counts are missing: the
/// partial ones stand.
pub fn the_last_counts_sent_are_the_ones_reported_test() {
  assert counted(1, Some(50)) == Some(usage(50))
  assert counted(1, None) == Some(usage(1))
}
