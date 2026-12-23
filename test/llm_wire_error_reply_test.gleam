//// An error status and its `Retry-After` are known before the body, so they
//// reach the caller however the body ends.

import gleam/bit_array
import gleam/http/response
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import http_gun
import http_gun/config as http_config
import http_gun/error as http_error
import http_gun/testing as http_testing
import json/blueprint/value
import llm_wire
import llm_wire/classify
import llm_wire/classify/question
import llm_wire/error
import llm_wire/internal/api
import llm_wire/internal/call
import llm_wire/internal/classification/runtime
import llm_wire/internal/limits
import llm_wire/internal/owner
import llm_wire/internal/stream_types
import llm_wire/limit
import llm_wire/message
import llm_wire/openai
import owner_provider_helper

fn reply(chunks, ending) {
  http_testing.Respond(
    response.new(429)
      |> response.set_header("retry-after", "9")
      |> response.set_body(list.map(chunks, bit_array.from_string)),
    ending,
  )
}

fn cut(reason) {
  http_testing.Aborted(http_error.new(reason, http_error.MaybeSent))
}

fn dropped() {
  cut(http_error.RequestFailed(http_error.PeerClosed))
}

fn play(exchange) -> http_gun.Client {
  http_testing.playback(http_testing.script([exchange]), http_config.default())
  |> should.be_ok
}

fn generation(change, reply) -> llm_wire.Failure {
  let assert Ok(prepared) =
    llm_wire.prepare(
      openai.new("k") |> openai.config |> change,
      llm_wire.request("m", [message.User("q")]),
    )
  let request = api.http_request(call.prepared_call(prepared))
  let client = play(http_testing.exchange(request, reply))
  let assert Error(failure) = llm_wire.run(client, prepared)
  http_gun.stop(client)
  failure
}

fn waits_nine_seconds(failure: llm_wire.Failure) -> Nil {
  assert llm_wire.advise(failure)
    == llm_wire.RetryAdvice(
      llm_wire.MayHelp,
      llm_wire.ProviderDelay(duration.seconds(9)),
    )
}

pub fn a_whole_error_body_test() {
  let failure =
    generation(fn(c) { c }, reply(["{}"], http_testing.Finished([])))
  assert failure.error
    == error.Status(
      429,
      None,
      None,
      error.WholeBody("{}"),
      Some(duration.seconds(9)),
    )
  assert failure.sent == llm_wire.Completed
  waits_nine_seconds(failure)
}

/// A quota that is used up and a passing rate limit are both a 429. The code
/// that tells them apart was in the part that did not arrive.
fn is_refused_and_cut(failure: llm_wire.Failure, body: String) -> Nil {
  assert failure.error
    == error.Status(
      429,
      None,
      None,
      error.CutBody(body),
      Some(duration.seconds(9)),
    )
  assert failure.sent == llm_wire.MaybeSent
  assert llm_wire.advise(failure)
    == llm_wire.RetryAdvice(
      llm_wire.Unknown,
      llm_wire.ProviderDelay(duration.seconds(9)),
    )
}

/// Classification and transcription read no error body, so the advice goes by
/// the status alone.
fn is_refused_unread(failure: llm_wire.Failure) -> Nil {
  assert failure.error
    == error.Status(
      429,
      None,
      None,
      error.UnreadBody,
      Some(duration.seconds(9)),
    )
  assert failure.sent == llm_wire.MaybeSent
  waits_nine_seconds(failure)
}

pub fn an_error_body_cut_by_the_deadline_test() {
  let ending = cut(http_error.DeadlineExceeded)
  generation(fn(c) { c }, reply(["{\"err", "or\": {"], ending))
  |> is_refused_and_cut("{\"error\": {")
}

pub fn an_error_body_cut_before_its_first_byte_test() {
  generation(fn(c) { c }, reply([], dropped())) |> is_refused_and_cut("")
}

pub fn an_error_body_cut_by_a_dropped_connection_test() {
  generation(fn(c) { c }, reply(["{"], dropped())) |> is_refused_and_cut("{")
}

pub fn an_error_body_over_the_limit_test() {
  // Over HTTP Gun's buffer, then over LLM Wire's own limit.
  let big = string.repeat("x", 3_000_000)
  generation(fn(c) { c }, reply([big], http_testing.Finished([])))
  |> is_refused_and_cut("")
  // The part within the limit is kept, up to its last whole character.
  generation(
    fn(c) { c |> llm_wire.with_limit(limit.ErrorBodyBytes, 6) },
    reply(["{\"a", "é🚀\"}"], http_testing.Finished([])),
  )
  |> is_refused_and_cut("{\"aé")
}

pub fn a_buffered_error_body_cut_short_test() {
  let assert Ok(prepared) =
    classify.prepare(
      classify.typesafe(),
      classify.config(fn() { "k" }),
      classify.request(
        "m",
        value.String("s"),
        question.ask("yes", question.noul(value.String("Is it?"), None)),
      ),
    )
  list.each([cut(http_error.DeadlineExceeded), dropped()], fn(ending) {
    let request = runtime.http_request(prepared)
    let client = play(http_testing.exchange(request, reply(["{"], ending)))
    let assert Error(failure) = classify.run(client, prepared)
    http_gun.stop(client)
    is_refused_unread(failure)
  })
}

/// The owner's own timer ends the call while the error body is read.
pub fn the_owner_timer_keeps_the_error_reply_test() {
  let assert Ok(stream) =
    owner_provider_helper.start_openai_stream(
      limits.default(),
      owner_provider_helper.timeouts(50, None, None),
      owner.TransportPort(fn() { Nil }, fn() { Nil }, fn() { Nil }),
    )
  let reply = stream_types.ErrorReply(429, Some(duration.seconds(9)), <<>>)
  owner.request_was_sent(stream, Some(reply))
  owner.feed_error_body(stream, <<"{\"err":utf8>>)
  let assert Ok(stream_types.StreamTerminal(
    stream_types.StreamFailed(problem, _),
    _,
  )) = owner.next(stream, Some(1000))
  assert problem
    == error.Status(
      429,
      None,
      None,
      error.CutBody("{\"err"),
      Some(duration.seconds(9)),
    )
}

pub fn a_cancelled_call_stays_cancelled_test() {
  let reply = stream_types.ErrorReply(429, Some(duration.seconds(9)), <<>>)
  assert stream_types.reported(error.Cancelled, Some(reply), error.CutBody)
    == error.Cancelled
}

/// A break in a successful reply is not an error status.
pub fn a_successful_reply_cut_short_keeps_its_own_error_test() {
  let ok =
    http_testing.Respond(
      response.new(200)
        |> response.set_header("content-type", "text/event-stream")
        |> response.set_header("retry-after", "9")
        |> response.set_body([<<"event: x\n">>]),
      cut(http_error.DeadlineExceeded),
    )
  let failure = generation(fn(c) { c }, ok)
  assert failure.error == error.DeadlineExceeded(error.WholeCall)
}
