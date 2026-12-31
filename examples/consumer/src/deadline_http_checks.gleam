//// Loopback consumer checks for nested deadlines and borrowed HTTP resources.

import gleam/erlang/process
import gleam/option.{None, Some}
import gleam/time/duration
import http_gun
import http_gun/config
import http_gun/deadline
import http_gun/destination
import http_gun/error as http_error
import llm_wire
import llm_wire/anthropic
import llm_wire/error
import llm_wire/message
import llm_wire/openai

@external(erlang, "retry_fixture", "endpoint")
fn endpoint() -> String

pub fn main() -> Nil {
  let assert Ok(started) =
    http_gun.start(
      config.default()
      |> config.with_destination(destination.loopback_only()),
    )
  // A short request timeout on the view: each call's own budget replaces it.
  let client = http_gun.with_timeout(started, duration.milliseconds(200))
  let assert True =
    passed(streaming_deadline(client, "/outer", 1000, duration.seconds(5)))
  wait_for_release(client, 200)
  let assert error.DeadlineExceeded(error.WholeCall) =
    streaming_deadline(client, "/own", 5000, duration.seconds(1))
  wait_for_release(client, 200)
  // The client's deadline stays a ceiling under a long call budget.
  let assert True =
    passed(streaming_deadline(client, "/infinite", 1000, duration.minutes(10)))
  wait_for_release(client, 200)
  reported_usage_survives(client)
  wait_for_release(client, 200)
  default_timeout_is_replaced(client)
  wait_for_release(client, 200)
  // The original client has no expired view and remains usable.
  let assert Ok(llm_wire.Answer(text: "x", ..)) =
    llm_wire.run(client, prepare("/health", duration.seconds(5)))
  http_gun.stop(started)
}

fn streaming_deadline(
  client: http_gun.Client,
  path: String,
  outer_ms: Int,
  own: duration.Duration,
) -> error.Error {
  let prepared = prepare(path, own)
  let outer = deadline.after(duration.milliseconds(outer_ms))
  let assert Ok(stream) =
    llm_wire.stream(http_gun.with_deadline(client, outer), prepared)
  // Accepted progress establishes that this is an active response, not an
  // admission timeout. The server keeps producing until the client closes.
  let assert Ok(llm_wire.Progress(_)) = llm_wire.next(stream)
  let assert Error(failure) = llm_wire.collect(stream)
  let assert llm_wire.MaybeSent = failure.sent
  let assert True = failure.partial_output
  let assert None = failure.usage
  failure.error
}

/// Whether the deadline of the application's client ended the call.
fn passed(failure: error.Error) -> Bool {
  case failure {
    error.Http(inner) -> http_error.reason(inner) == http_error.DeadlineExceeded
    _ -> False
  }
}

fn wait_for_release(client: http_gun.Client, attempts: Int) -> Nil {
  let assert Ok(stats) = http_gun.stats(client)
  case stats.open_bodies, stats.queued_requests {
    0, 0 -> Nil
    _, _ -> {
      let assert True = attempts > 0
      process.sleep(10)
      wait_for_release(client, attempts - 1)
    }
  }
}

fn prepare(path: String, own: duration.Duration) -> llm_wire.Prepared(String) {
  let assert Ok(prepared) =
    llm_wire.prepare(
      openai.new("local-fixture")
        |> openai.config
        |> llm_wire.with_endpoint(endpoint() <> path)
        |> llm_wire.with_call_timeout(own)
        |> llm_wire.with_first_token_timeout(llm_wire.Infinity)
        |> llm_wire.with_idle_timeout(llm_wire.Infinity),
      llm_wire.request("fixture", [llm_wire.user("hi")]),
    )
  prepared
}

fn default_timeout_is_replaced(client: http_gun.Client) -> Nil {
  let prepared = prepare("/default", duration.seconds(5))
  let assert Ok(stream) = llm_wire.stream(client, prepared)
  let assert Ok(llm_wire.Progress(_)) = llm_wire.next(stream)
  // The fixture holds completion behind a release request. Wait past the
  // view's 200ms request timeout before allowing completion; no short upper
  // bound.
  process.sleep(300)
  let assert Ok(llm_wire.Answer(text: "x", ..)) =
    llm_wire.run(client, prepare("/release", duration.seconds(5)))
  let assert Ok(llm_wire.Answer(text: "x", ..)) = llm_wire.collect(stream)
  Nil
}

fn reported_usage_survives(client: http_gun.Client) -> Nil {
  let assert Ok(prepared) =
    llm_wire.prepare(
      anthropic.new("local-fixture")
        |> anthropic.config
        |> llm_wire.with_endpoint(endpoint() <> "/usage")
        |> llm_wire.with_call_timeout(duration.minutes(10))
        |> llm_wire.with_first_token_timeout(llm_wire.Infinity)
        |> llm_wire.with_idle_timeout(llm_wire.Infinity),
      llm_wire.request("fixture", [llm_wire.user("hi")]),
    )
  let outer = deadline.after(duration.seconds(1))
  let assert Error(failure) =
    llm_wire.run(http_gun.with_deadline(client, outer), prepared)
  let assert True = passed(failure.error)
  let assert llm_wire.MaybeSent = failure.sent
  let assert True = failure.partial_output
  let assert Some(message.Usage(4, 2, 6, None, None, None)) = failure.usage
  Nil
}
