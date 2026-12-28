//// Classification and transcription read one whole reply instead of a stream.
//// A call that fails reports the same facts as in generation: the provider's
//// code, what arrived of its error, the wait it asked for, and the cost.

import gleam/bit_array
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import http_gun
import http_gun/config as http_config
import http_gun/error as http_error
import http_gun/testing as http_testing
import json/blueprint/value
import llm_wire
import llm_wire/classify
import llm_wire/classify/question
import llm_wire/error
import llm_wire/internal/classification/runtime
import llm_wire/limit
import llm_wire/message
import llm_wire/transcribe

fn reply(status, chunks, ending) -> http_testing.Reply {
  http_testing.Respond(
    response.new(status)
      |> response.set_header("retry-after", "9")
      |> response.set_body(list.map(chunks, bit_array.from_string)),
    ending,
  )
}

fn whole(status, body) -> http_testing.Reply {
  reply(status, [body], http_testing.Finished([]))
}

fn dropped(status, chunks) -> http_testing.Reply {
  reply(
    status,
    chunks,
    http_testing.Aborted(http_error.new(
      http_error.RequestFailed(http_error.PeerClosed),
      http_error.MaybeSent,
    )),
  )
}

fn play(exchange) -> http_gun.Client {
  let assert Ok(client) =
    http_testing.playback(
      http_testing.script([exchange]),
      http_config.default(),
    )
  client
}

fn classification(reply) -> llm_wire.Failure {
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
  let client =
    play(http_testing.exchange(runtime.http_request(prepared), reply))
  let assert Error(failure) = classify.run(client, prepared)
  http_gun.stop(client)
  failure
}

fn transcription(reply) -> llm_wire.Failure {
  let assert Ok(audio) = transcribe.audio(<<"a">>, "audio/wav", 10)
  let assert Ok(prepared) =
    transcribe.prepare(transcribe.google("k"), transcribe.settings("m"), audio)
  let assert Ok(request) =
    request.to("https://generativelanguage.googleapis.com/v1beta/interactions")
  let request =
    request
    |> request.set_method(http.Post)
    |> request.set_header("x-goog-api-key", "k")
    |> request.set_header("content-type", "application/json")
    |> request.set_body(
      bit_array.from_string(transcribe.request_json(prepared)),
    )
  let client = play(http_testing.exchange(request, reply))
  let assert Error(failure) = transcribe.run(client, prepared)
  http_gun.stop(client)
  failure
}

const quota =
  "{\"error\":{\"code\":\"quota_exceeded\",\"message\":\"Daily quota.\"}}"

// --- the provider's error ----------------------------------------------------

pub fn a_whole_error_reply_carries_the_providers_code_test() {
  list.each([classification, transcription], fn(call) {
    let failure = call(whole(429, quota))
    assert failure.error
      == error.Status(
        429,
        Some("quota_exceeded"),
        Some("Daily quota."),
        error.WholeBody(quota),
        Some(duration.seconds(9)),
      )
    assert failure.sent == llm_wire.Completed
  })
}

pub fn a_cut_error_reply_carries_the_part_that_arrived_test() {
  list.each([classification, transcription], fn(call) {
    let failure = call(dropped(429, ["{\"err", "or\": {"]))
    assert failure.error
      == error.Status(
        429,
        None,
        None,
        error.CutBody("{\"error\": {"),
        Some(duration.seconds(9)),
      )
    assert failure.sent == llm_wire.MaybeSent
  })
}

pub fn an_error_reply_over_the_limit_carries_the_part_within_it_test() {
  let most = limit.default(limit.ErrorBodyBytes)
  list.each([classification, transcription], fn(call) {
    let failure = call(whole(503, string.repeat("x", most + 1)))
    let assert error.Status(503, None, None, error.CutBody(arrived), Some(_)) =
      failure.error
    assert arrived == string.repeat("x", most)
    assert failure.sent == llm_wire.MaybeSent
  })
}

// --- what to do next ---------------------------------------------------------

/// Google documents these codes for the Interactions API:
/// https://aistudio.google.com/docs/api-errors
pub fn a_used_up_transcription_quota_is_not_a_passing_limit_test() {
  let advice = fn(status, code) {
    let body = "{\"error\":{\"code\":\"" <> code <> "\",\"message\":\"m\"}}"
    llm_wire.advise(transcription(whole(status, body)))
  }
  let wait = llm_wire.ProviderDelay(duration.seconds(9))
  assert advice(429, "quota_exceeded")
    == llm_wire.RetryAdvice(llm_wire.WillNotHelpUnchanged, llm_wire.Backoff)
  assert advice(402, "payment_required")
    == llm_wire.RetryAdvice(llm_wire.WillNotHelpUnchanged, wait)
  assert advice(429, "rate_limit_exceeded")
    == llm_wire.RetryAdvice(llm_wire.MayHelp, wait)
  assert advice(429, "too_many_requests")
    == llm_wire.RetryAdvice(llm_wire.MayHelp, wait)
}

pub fn a_cut_transcription_429_may_hide_a_used_up_quota_test() {
  let wait = llm_wire.ProviderDelay(duration.seconds(9))
  assert llm_wire.advise(transcription(dropped(429, ["{\"error\""])))
    == llm_wire.RetryAdvice(llm_wire.Unknown, wait)
  // The whole error had arrived when the connection dropped.
  assert llm_wire.advise(transcription(dropped(429, [quota])))
    == llm_wire.RetryAdvice(llm_wire.WillNotHelpUnchanged, llm_wire.Backoff)
}

// --- what it cost ------------------------------------------------------------

pub fn a_refused_transcription_reply_says_what_it_cost_test() {
  let usage =
    ",\"usage\":{\"total_input_tokens\":7,\"total_output_tokens\":23,\"total_thought_tokens\":49,\"total_cached_tokens\":3,\"total_tokens\":79}}"
  list.each(
    [
      "{\"status\":\"incomplete\",\"steps\":[]",
      "{\"status\":\"failed\"",
      "{\"status\":\"completed\",\"steps\":[]",
      "{\"status\":\"completed\",\"steps\":[{\"type\":\"model_output\",\"content\":[{\"type\":\"text\",\"text\":42}]}]",
    ],
    fn(answer) {
      let failure = transcription(whole(200, answer <> usage))
      assert error.kind(failure.error) == error.UnusableResponse
      assert failure.usage
        == Some(message.Usage(
          input_tokens: 7,
          output_tokens: 72,
          total_tokens: 79,
          thought_tokens: Some(49),
          cache_read_tokens: Some(3),
          cache_write_tokens: None,
        ))
    },
  )
}

pub fn a_refused_classification_reply_says_what_it_cost_test() {
  let usage = ",\"usage\":{\"input_tokens\":12,\"output_tokens\":8}}"
  list.each(
    [
      // A kind of answer that this version does not know.
      "{\"model\":\"m\",\"answers\":{\"yes\":{\"type\":\"new\"}}",
      "{\"model\":\" \",\"answers\":{\"yes\":{\"type\":\"noul\",\"noul\":0.9}}",
      "{\"answers\":{\"yes\":{\"type\":\"noul\",\"noul\":0.9}}",
    ],
    fn(answer) {
      let failure = classification(whole(200, answer <> usage))
      assert error.kind(failure.error) == error.UnusableResponse
      assert failure.usage == Some(message.Usage(12, 8, 20, None, None, None))
    },
  )
}
