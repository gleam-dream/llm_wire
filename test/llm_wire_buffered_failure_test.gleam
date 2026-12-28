//// Classification and transcription read one whole reply instead of a stream.
//// A call that fails reports the same facts as in generation: the provider's
//// code, what arrived of its error, the wait it asked for, and the cost.

import gleam/bit_array
import gleam/erlang/process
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
import llm_wire/limit
import llm_wire/message
import llm_wire/telemetry
import llm_wire/testing
import llm_wire/transcribe
import sinal

fn reply(
  status: Int,
  chunks: List(String),
  ending: http_testing.Ending,
) -> http_testing.Reply {
  http_testing.Respond(
    response.new(status)
      |> response.set_header("retry-after", "9")
      |> response.set_body(list.map(chunks, bit_array.from_string)),
    ending,
  )
}

fn whole(status: Int, body: String) -> http_testing.Reply {
  reply(status, [body], http_testing.Finished([]))
}

fn cut(
  status: Int,
  chunks: List(String),
  reason: http_error.Reason,
) -> http_testing.Reply {
  let failure = http_error.new(reason, http_error.MaybeSent)
  reply(status, chunks, http_testing.Aborted(failure))
}

fn dropped(status: Int, chunks: List(String)) -> http_testing.Reply {
  cut(status, chunks, http_error.RequestFailed(http_error.PeerClosed))
}

fn play(exchange: http_testing.Exchange) -> http_gun.Client {
  let assert Ok(client) =
    http_testing.playback(
      http_testing.script([exchange]),
      http_config.default(),
    )
  client
}

fn classification(reply: http_testing.Reply) -> llm_wire.Failure {
  classification_with(classify.typesafe(), reply)
}

fn classification_with(
  wire: classify.Wire,
  reply: http_testing.Reply,
) -> llm_wire.Failure {
  let assert Ok(prepared) =
    classify.prepare(
      wire,
      classify.config(fn() { "k" }),
      classify.request(
        "m",
        value.String("s"),
        question.ask("yes", question.noul(value.String("Is it?"), None)),
      ),
    )
  let request =
    testing.classification_exchange(
      prepared,
      testing.classification_response(""),
    )
    |> http_testing.request
  let client = play(http_testing.exchange(request, reply))
  let assert Error(failure) = classify.run(client, prepared)
  http_gun.stop(client)
  failure
}

fn transcription(reply: http_testing.Reply) -> llm_wire.Failure {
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

pub fn a_whole_error_reply_carries_the_providers_code_test() -> Nil {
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

pub fn a_cut_error_reply_carries_the_part_that_arrived_test() -> Nil {
  let arrived = ["{\"err", "or\": {"]
  let replies = [
    dropped(429, arrived),
    cut(429, arrived, http_error.DeadlineExceeded),
  ]
  list.each([classification, transcription], fn(call) {
    list.each(replies, fn(reply) {
      let failure = call(reply)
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
  })
}

/// A caller who cancelled knows why the call ended.
pub fn a_cancelled_call_stays_cancelled_test() -> Nil {
  list.each([classification, transcription], fn(call) {
    let failure = call(cut(429, ["{"], http_error.Cancelled))
    assert failure.error == error.Cancelled
    assert failure.sent == llm_wire.MaybeSent
  })
}

pub fn a_successful_reply_that_breaks_off_keeps_its_own_error_test() -> Nil {
  list.each([classification, transcription], fn(call) {
    let failure = call(cut(200, ["{"], http_error.DeadlineExceeded))
    assert failure.error == error.DeadlineExceeded(error.WholeCall)
    assert failure.sent == llm_wire.MaybeSent
  })
}

pub fn an_error_reply_over_the_limit_carries_the_part_within_it_test() -> Nil {
  let most = limit.default(limit.ErrorBodyBytes)
  list.each([classification, transcription], fn(call) {
    let failure = call(whole(503, string.repeat("x", most + 1)))
    let assert error.Status(503, None, None, error.CutBody(arrived), Some(_)) =
      failure.error
    assert arrived == string.repeat("x", most)
    assert failure.sent == llm_wire.MaybeSent
  })
}

/// An observer sees that the reply had started, also when its body broke off.
pub fn a_reply_that_breaks_off_is_observed_as_started_test() -> Nil {
  let seen = process.new_subject()
  let caller = process.self()
  let observer =
    sinal.observe(telemetry.event(), fn(_, meta) {
      case process.self() == caller {
        True -> process.send(seen, meta.stage)
        False -> Nil
      }
    })
  list.each([classification, transcription], fn(call) {
    let _ = call(dropped(200, ["{"]))
    list.each(
      [
        telemetry.Started,
        telemetry.RequestSent,
        telemetry.Terminal,
        telemetry.Cleanup,
      ],
      fn(stage) {
        assert process.receive(seen, 0) == Ok(stage)
      },
    )
  })
  let _ = sinal.detach(observer)
  Nil
}

/// The provider writes the code, so it must not start a new line in a log.
pub fn a_code_with_a_line_break_is_described_on_one_line_test() -> Nil {
  let body = "{\"error\":{\"code\":\"busy\\r\\nadmin\\u2028ok\"}}"
  let failure = classification(whole(503, body))
  let assert error.Status(code: Some("busy\r\nadmin\u{2028}ok"), ..) =
    failure.error
  assert llm_wire.describe_failure(failure)
    == "Provider answered with HTTP status 503 busy  admin ok (typesafe, completed)"
  assert llm_wire.describe_failure(
      llm_wire.Failure(..failure, provider: message.Custom("my\nown")),
    )
    == "Provider answered with HTTP status 503 busy  admin ok (my own, completed)"
}

// --- what to do next ---------------------------------------------------------

/// Google documents these codes for the Interactions API:
/// https://aistudio.google.com/docs/api-errors
pub fn a_used_up_transcription_quota_is_not_a_passing_limit_test() -> Nil {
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

pub fn a_cut_transcription_429_may_hide_a_used_up_quota_test() -> Nil {
  let wait = llm_wire.ProviderDelay(duration.seconds(9))
  assert llm_wire.advise(transcription(dropped(429, ["{\"error\""])))
    == llm_wire.RetryAdvice(llm_wire.Unknown, wait)
  // The whole error had arrived when the connection dropped.
  assert llm_wire.advise(transcription(dropped(429, [quota])))
    == llm_wire.RetryAdvice(llm_wire.WillNotHelpUnchanged, llm_wire.Backoff)
}

// --- what it cost ------------------------------------------------------------

pub fn a_refused_transcription_reply_says_what_it_cost_test() -> Nil {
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

pub fn a_refused_classification_reply_says_what_it_cost_test() -> Nil {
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

/// A wire of the application states the cost of a reply it refuses. Counts
/// below zero are no counts.
pub fn a_custom_wire_states_the_cost_of_a_refusal_test() -> Nil {
  let refuse = fn(usage) {
    let wire =
      classify.wire(
        message.Custom("own"),
        "https://own.example/classify",
        fn(_, _, _) { Ok("{}") },
        fn(_) { classify.undecodable(error.Protocol("no answer"), usage) },
      )
    classification_with(wire, whole(200, "{}"))
  }
  let counted = Some(message.Usage(12, 8, 20, None, None, None))
  let failure = refuse(counted)
  assert failure.error == error.Protocol("no answer")
  assert failure.usage == counted
  assert failure.sent == llm_wire.Completed
  list.each(
    [
      message.Usage(-1, 8, 7, None, None, None),
      message.Usage(12, 8, 20, Some(-1), None, None),
      message.Usage(12, 8, 20, None, Some(-1), None),
      message.Usage(12, 8, 20, None, None, Some(-1)),
    ],
    fn(usage) {
      let negative = refuse(Some(usage))
      assert negative.error == error.Protocol("no answer")
      assert negative.usage == None
    },
  )
}
