//// Retry advice. `retry.assess(provider, error)` became
//// `llm_wire.advise(failure)`: the provider and error now travel in the
//// `Failure`, and the advice also carries the `Retry-After` delay.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import gleeunit/should
import http_gun/destination
import http_gun/error as http_error
import json/blueprint/codec
import llm_wire
import llm_wire/error
import llm_wire/limit
import llm_wire/message

fn failure(
  provider: message.Provider,
  problem: error.Error,
) -> llm_wire.Failure {
  llm_wire.Failure(
    error: problem,
    sent: llm_wire.MaybeSent,
    partial_output: False,
    provider:,
    usage: None,
  )
}

fn prospect(
  provider: message.Provider,
  problem: error.Error,
) -> llm_wire.RetryProspect {
  llm_wire.advise(failure(provider, problem)).prospect
}

fn status(code: Int) -> error.Error {
  error.Status(code, None, None, error.WholeBody(""), None)
}

pub fn local_error_causes_have_separate_prospects_test() {
  // Configuration and preparation errors are now `error.PrepareError`
  // values returned by `prepare`; they never become a `Failure`, so they
  // have no retry advice. A resource limit at prepare is
  // `RequestTooLarge`; at runtime it is `LimitExceeded`, checked here.
  let cases = [
    #(
      error.LimitExceeded(limit.RequestBytes, 1024, 2048),
      llm_wire.WillNotHelpUnchanged,
    ),
    #(error.Cancelled, llm_wire.WillNotHelpUnchanged),
    // `TransportError("connection reset")` is now an HTTP Gun failure.
    #(
      error.Http(http_error.new(
        http_error.RequestFailed(http_error.ConnectionReset),
        http_error.MaybeSent,
      )),
      llm_wire.MayHelp,
    ),
    // The overall and idle deadlines became the whole-call, first-token
    // and idle-gap timers; the read deadline is gone.
    #(error.DeadlineExceeded(error.WholeCall), llm_wire.MayHelp),
    #(error.DeadlineExceeded(error.FirstToken), llm_wire.MayHelp),
    #(error.DeadlineExceeded(error.IdleGap), llm_wire.MayHelp),
    #(error.Protocol("malformed frame"), llm_wire.Unknown),
    #(
      error.InvalidOutput("{}", error.DecodeRejected(codec_failure())),
      llm_wire.Unknown,
    ),
    #(error.Stopped, llm_wire.Unknown),
  ]
  list.each(cases, fn(row) {
    let #(problem, expected) = row
    prospect(message.OpenAI, problem) |> should.equal(expected)
  })
}

fn codec_failure() -> codec.DecodeError {
  let assert Error(problem) =
    codec.decode_json(codec.int(), "\"missing field\"")
  problem
}

pub fn common_http_statuses_work_for_every_provider_test() {
  let cases = [
    #(408, llm_wire.MayHelp),
    #(429, llm_wire.MayHelp),
    #(500, llm_wire.MayHelp),
    #(502, llm_wire.MayHelp),
    #(503, llm_wire.MayHelp),
    #(504, llm_wire.MayHelp),
    #(400, llm_wire.WillNotHelpUnchanged),
    #(401, llm_wire.WillNotHelpUnchanged),
    #(403, llm_wire.WillNotHelpUnchanged),
    #(404, llm_wire.WillNotHelpUnchanged),
    #(405, llm_wire.WillNotHelpUnchanged),
    #(406, llm_wire.WillNotHelpUnchanged),
    #(410, llm_wire.WillNotHelpUnchanged),
    #(413, llm_wire.WillNotHelpUnchanged),
    #(415, llm_wire.WillNotHelpUnchanged),
    #(422, llm_wire.WillNotHelpUnchanged),
    #(501, llm_wire.WillNotHelpUnchanged),
    #(505, llm_wire.WillNotHelpUnchanged),
    #(200, llm_wire.Unknown),
    #(301, llm_wire.Unknown),
    #(409, llm_wire.Unknown),
    #(418, llm_wire.Unknown),
    #(599, llm_wire.Unknown),
  ]
  list.each(providers(), fn(provider) {
    list.each(cases, fn(row) {
      let #(code, expected) = row
      prospect(provider, status(code)) |> should.equal(expected)
    })
  })
}

pub fn overloaded_status_is_scoped_to_anthropic_test() {
  list.each(providers(), fn(provider) {
    let expected = case provider {
      message.Anthropic -> llm_wire.MayHelp
      _ -> llm_wire.Unknown
    }
    prospect(provider, status(529)) |> should.equal(expected)
  })
}

pub fn documented_provider_codes_distinguish_transience_from_required_changes_test() {
  let cases = [
    #(message.OpenAI, "server_error", llm_wire.MayHelp),
    #(message.OpenAI, "rate_limit_exceeded", llm_wire.MayHelp),
    #(message.OpenAI, "slow_down", llm_wire.MayHelp),
    #(message.OpenAI, "server_is_overloaded", llm_wire.MayHelp),
    #(message.OpenAI, "invalid_prompt", llm_wire.WillNotHelpUnchanged),
    #(message.OpenAI, "insufficient_quota", llm_wire.WillNotHelpUnchanged),
    #(message.OpenAI, "credit_balance_exhausted", llm_wire.WillNotHelpUnchanged),
    #(
      message.OpenAI,
      "organization_spend_limit_exceeded",
      llm_wire.WillNotHelpUnchanged,
    ),
    #(
      message.OpenAI,
      "project_spend_limit_exceeded",
      llm_wire.WillNotHelpUnchanged,
    ),
    #(
      message.OpenAI,
      "organization_usage_limit_exceeded",
      llm_wire.WillNotHelpUnchanged,
    ),
    #(message.Anthropic, "overloaded_error", llm_wire.MayHelp),
    #(message.Anthropic, "rate_limit_error", llm_wire.MayHelp),
    #(message.Anthropic, "api_error", llm_wire.MayHelp),
    #(message.Anthropic, "timeout_error", llm_wire.MayHelp),
    #(message.Anthropic, "invalid_request_error", llm_wire.WillNotHelpUnchanged),
    #(message.Anthropic, "authentication_error", llm_wire.WillNotHelpUnchanged),
    #(message.Anthropic, "billing_error", llm_wire.WillNotHelpUnchanged),
    #(message.Anthropic, "permission_error", llm_wire.WillNotHelpUnchanged),
    #(message.Anthropic, "not_found_error", llm_wire.WillNotHelpUnchanged),
    #(message.Anthropic, "request_too_large", llm_wire.WillNotHelpUnchanged),
    // 409: "Resolve the conflict, then retry the request."
    #(message.Anthropic, "conflict_error", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "RESOURCE_EXHAUSTED", llm_wire.MayHelp),
    #(message.Google, "INTERNAL", llm_wire.MayHelp),
    #(message.Google, "UNAVAILABLE", llm_wire.MayHelp),
    #(message.Google, "DEADLINE_EXCEEDED", llm_wire.MayHelp),
    #(message.Google, "INVALID_ARGUMENT", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "FAILED_PRECONDITION", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "UNAUTHENTICATED", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "PERMISSION_DENIED", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "NOT_FOUND", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "rate_limit_exceeded", llm_wire.MayHelp),
    #(message.Google, "too_many_requests", llm_wire.MayHelp),
    #(message.Google, "api_error", llm_wire.MayHelp),
    #(message.Google, "service_unavailable", llm_wire.MayHelp),
    #(message.Google, "deadline_exceeded", llm_wire.MayHelp),
    #(message.Google, "invalid_request", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "failed_precondition", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "out_of_range", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "parameter_unknown", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "authentication", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "payment_required", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "permission_denied", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "not_found", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "model_not_found", llm_wire.WillNotHelpUnchanged),
    #(message.Google, "unimplemented", llm_wire.WillNotHelpUnchanged),
  ]
  list.each(cases, fn(row) {
    let #(provider, code, expected) = row
    prospect(provider, error.Provider(Some(code), ""))
    |> should.equal(expected)
  })
}

pub fn unknown_codes_never_guess_from_names_or_diagnostic_text_test() {
  let cases = [
    #(message.OpenAI, "rate_limit"),
    #(message.OpenAI, "overloaded_error"),
    #(message.Anthropic, "server_error"),
    #(message.Anthropic, "already_exists"),
    #(message.Google, "unavailable"),
    #(message.Google, "ABORTED"),
    #(message.Custom("anthropic"), "overloaded_error"),
    #(message.Custom("openai"), "rate_limit_exceeded"),
    #(message.Custom("google"), "UNAVAILABLE"),
  ]
  list.each(cases, fn(row) {
    let #(provider, code) = row
    prospect(
      provider,
      error.Provider(Some(code), "Temporary failure: retry now"),
    )
    |> should.equal(llm_wire.Unknown)
  })
  list.each(providers(), fn(provider) {
    prospect(provider, error.Provider(None, "rate_limit_exceeded"))
    |> should.equal(llm_wire.Unknown)
    prospect(provider, error.Provider(Some("new_code"), "retry"))
    |> should.equal(llm_wire.Unknown)
  })
}

pub fn status_prospect_reads_the_provider_code_not_the_body_test() {
  // The provider's code decides where it is known: an exhausted quota is a
  // 429 that waiting does not fix. The advice still returns the status's
  // `Retry-After` delay unchanged.
  llm_wire.advise(failure(
    message.OpenAI,
    error.Status(
      status: 429,
      code: Some("insufficient_quota"),
      message: Some("You exceeded your current quota."),
      body: error.WholeBody("{}"),
      retry_after: Some(duration.seconds(60)),
    ),
  ))
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.WillNotHelpUnchanged,
    llm_wire.ProviderDelay(duration.seconds(60)),
  ))
  // Without a code, advice follows the status alone; the body is never
  // parsed again.
  llm_wire.advise(failure(
    message.OpenAI,
    error.Status(
      status: 429,
      code: None,
      message: None,
      body: error.WholeBody("{\"error\":{\"code\":\"insufficient_quota\"}}"),
      retry_after: None,
    ),
  ))
  |> should.equal(llm_wire.RetryAdvice(llm_wire.MayHelp, llm_wire.Backoff))
  // A code advice does not know leaves the status in charge.
  llm_wire.advise(failure(
    message.OpenAI,
    error.Status(
      status: 400,
      code: Some("a_new_code"),
      message: None,
      body: error.WholeBody("retry later"),
      retry_after: Some(duration.seconds(1)),
    ),
  ))
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.WillNotHelpUnchanged,
    llm_wire.ProviderDelay(duration.seconds(1)),
  ))
}

// --- HTTP Gun failures ---------------------------------------------------------

fn http_failure(
  reason: http_error.Reason,
  headers: List(#(String, String)),
) -> llm_wire.Failure {
  failure(
    message.OpenAI,
    error.Http(
      http_error.new(reason, http_error.MaybeSent)
      |> http_error.with_headers(headers),
    ),
  )
}

pub fn http_failures_are_classified_by_their_kind_test() {
  let cases = [
    #(
      http_error.InvalidRequest(http_error.InvalidHeader),
      http_error.InvalidInput,
      llm_wire.WillNotHelpUnchanged,
    ),
    #(
      http_error.DestinationRejected(destination.PlaintextRefused(
        destination.Private,
      )),
      http_error.Refused,
      llm_wire.WillNotHelpUnchanged,
    ),
    #(http_error.AdmissionFull, http_error.Unavailable, llm_wire.MayHelp),
    #(
      http_error.ConnectionFailed(http_error.ConnectionRefused),
      http_error.Network,
      llm_wire.MayHelp,
    ),
    #(http_error.ConnectTimeout, http_error.TimedOut, llm_wire.MayHelp),
    #(
      http_error.LimitExceeded(http_error.ResponseBodyBytes, 10, 11),
      http_error.TooLarge,
      llm_wire.WillNotHelpUnchanged,
    ),
    #(
      http_error.Cancelled,
      http_error.CancelledLocally,
      llm_wire.WillNotHelpUnchanged,
    ),
    #(http_error.ReadConflict, http_error.Misuse, llm_wire.WillNotHelpUnchanged),
    #(
      http_error.PlaybackExhausted,
      http_error.Playback,
      llm_wire.WillNotHelpUnchanged,
    ),
  ]
  list.each(cases, fn(row) {
    let #(reason, kind, expected) = row
    let failed = http_failure(reason, [])
    let assert error.Http(inner) = failed.error
    http_error.kind(inner) |> should.equal(kind)
    llm_wire.advise(failed)
    |> should.equal(llm_wire.RetryAdvice(expected, llm_wire.Backoff))
  })
}

fn after(headers: List(#(String, String))) -> Option(duration.Duration) {
  case
    llm_wire.advise(http_failure(
      http_error.RequestFailed(http_error.PeerClosed),
      headers,
    )).delay
  {
    llm_wire.ProviderDelay(wait) -> Some(wait)
    llm_wire.Backoff -> None
  }
}

pub fn http_failures_read_retry_after_in_seconds_test() {
  after([#("retry-after", "5")]) |> should.equal(Some(duration.seconds(5)))
  // Header names match case-insensitively.
  after([#("Retry-After", " 12 ")]) |> should.equal(Some(duration.seconds(12)))
  after([]) |> should.equal(None)
  after([#("retry-after", "soon")]) |> should.equal(None)
  after([#("retry-after", "-3")]) |> should.equal(None)
}

pub fn http_failures_read_retry_after_as_an_http_date_test() {
  let at =
    timestamp.system_time()
    |> timestamp.add(duration.seconds(120))
    |> timestamp.to_http_date
  let assert Some(delay) = after([#("retry-after", at)])
  let #(seconds, _) = duration.to_seconds_and_nanoseconds(delay)
  { seconds >= 115 && seconds <= 120 } |> should.be_true
  // A date in the past asks for no delay.
  after([#("retry-after", "Wed, 21 Oct 2015 07:28:00 GMT")])
  |> should.equal(Some(duration.seconds(0)))
}

fn providers() -> List(message.Provider) {
  [message.OpenAI, message.Anthropic, message.Google, message.Custom("example")]
}

// --- typed delay ------------------------------------------------------------

pub fn a_provider_delay_and_a_missing_one_are_different_advice_test() {
  let with_header =
    failure(
      message.OpenAI,
      error.Status(
        503,
        None,
        None,
        error.WholeBody(""),
        Some(duration.seconds(30)),
      ),
    )
  let without =
    failure(
      message.OpenAI,
      error.Status(503, None, None, error.WholeBody(""), None),
    )
  llm_wire.advise(with_header)
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.MayHelp,
    llm_wire.ProviderDelay(duration.seconds(30)),
  ))
  llm_wire.advise(without)
  |> should.equal(llm_wire.RetryAdvice(llm_wire.MayHelp, llm_wire.Backoff))
}

pub fn failures_without_response_headers_advise_a_backoff_test() {
  let cases = [
    error.DeadlineExceeded(error.WholeCall),
    error.Provider(Some("rate_limit_exceeded"), "slow down"),
    error.Provider(None, "unknown"),
    error.Cancelled,
    error.Stopped,
    error.Protocol("bad frame"),
  ]
  list.each(cases, fn(problem) {
    llm_wire.advise(failure(message.OpenAI, problem)).delay
    |> should.equal(llm_wire.Backoff)
  })
}

/// grind's choice: snooze for a provider's delay without spending an
/// attempt until its own snooze cap, back off otherwise, and discard when a
/// retry will not help. The cap matters: a provider can name a delay for a
/// quota that waiting never clears (ADR 0029).
pub fn a_scheduler_chooses_snooze_backoff_or_discard_from_the_advice_test() {
  let max_snoozes = 3
  let choose = fn(problem, snoozes) {
    case llm_wire.advise(failure(message.Anthropic, problem)) {
      llm_wire.RetryAdvice(llm_wire.MayHelp, llm_wire.ProviderDelay(_))
        if snoozes < max_snoozes
      -> "snooze"
      llm_wire.RetryAdvice(llm_wire.MayHelp, _) -> "backoff"
      llm_wire.RetryAdvice(_, _) -> "discard"
    }
  }
  let limited =
    error.Status(
      429,
      None,
      None,
      error.WholeBody(""),
      Some(duration.seconds(2)),
    )
  choose(limited, 0) |> should.equal("snooze")
  // Past the cap, the same advice spends an attempt instead.
  choose(limited, max_snoozes) |> should.equal("backoff")
  choose(error.Status(529, None, None, error.WholeBody(""), None), 0)
  |> should.equal("backoff")
  choose(error.Status(401, None, None, error.WholeBody(""), None), 0)
  |> should.equal("discard")
}

// --- Google quota details (ADR 0029) -----------------------------------------

fn google_quota(details: String, after: Option(duration.Duration)) {
  let body =
    "{\"error\":{\"code\":429,\"message\":\"Quota exceeded for metric PerDay, limit: 0\",\"status\":\"RESOURCE_EXHAUSTED\",\"details\":["
    <> details
    <> "]}}"
  llm_wire.advise(failure(
    message.Google,
    error.Status(
      429,
      Some("RESOURCE_EXHAUSTED"),
      None,
      error.WholeBody(body),
      after,
    ),
  ))
}

fn quota_failure(violation: String) -> String {
  "{\"@type\":\"type.googleapis.com/google.rpc.QuotaFailure\",\"violations\":["
  <> violation
  <> "]}"
}

const retry_info =
  "{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"27s\"}"

/// A free-tier model with a zero quota, as Google answers it: proto3 JSON
/// leaves the zero limit out, so only the per-day quota id tells it apart.
/// Its RetryInfo delay is not passed on.
pub fn google_zero_quota_will_not_help_test() {
  google_quota(
    quota_failure(
      "{\"quotaMetric\":\"generativelanguage.googleapis.com/generate_content_free_tier_requests\",\"quotaId\":\"GenerateRequestsPerDayPerProjectPerModel-FreeTier\",\"quotaDimensions\":{\"location\":\"global\",\"model\":\"gemini-3.8-pro\"}},{\"quotaMetric\":\"generativelanguage.googleapis.com/generate_content_free_tier_requests\",\"quotaId\":\"GenerateRequestsPerMinutePerProjectPerModel-FreeTier\",\"quotaDimensions\":{\"location\":\"global\",\"model\":\"gemini-3.8-pro\"}}",
    )
      <> ","
      <> retry_info,
    None,
  )
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.WillNotHelpUnchanged,
    llm_wire.Backoff,
  ))
}

/// An exhausted quota is Backoff even when the provider also sent a
/// Retry-After: the delay names no time at which waiting clears it.
pub fn google_exhausted_quota_is_backoff_despite_retry_after_test() {
  google_quota(
    quota_failure(
      "{\"quotaId\":\"GenerateRequestsPerDayPerProjectPerModel-FreeTier\"}",
    )
      <> ","
      <> retry_info,
    Some(duration.seconds(30)),
  )
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.WillNotHelpUnchanged,
    llm_wire.Backoff,
  ))
}

/// A zero quota that lists only per-minute violations cannot be told from a
/// passing rate (ADR 0029's known gap): it may help after Google's delay.
pub fn google_per_minute_only_quota_may_help_after_its_retry_delay_test() {
  google_quota(
    quota_failure(
      "{\"quotaMetric\":\"generativelanguage.googleapis.com/generate_content_free_tier_input_token_count\",\"quotaId\":\"GenerateContentInputTokensPerModelPerMinute-FreeTier\",\"quotaDimensions\":{\"location\":\"global\",\"model\":\"gemini-3.8-pro\"}}",
    )
      <> ","
      <> retry_info,
    None,
  )
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.MayHelp,
    llm_wire.ProviderDelay(duration.seconds(27)),
  ))
}

/// A malformed violation does not hide a per-day one beside it.
pub fn a_malformed_violation_does_not_hide_a_per_day_one_test() {
  google_quota(
    quota_failure(
      "{\"quotaId\":7},\"garbage\",{\"quotaId\":\"GenerateRequestsPerDayPerProjectPerModel-FreeTier\"}",
    ),
    None,
  )
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.WillNotHelpUnchanged,
    llm_wire.Backoff,
  ))
}

/// A quota error inside a stream has no body to read, so it keeps the code's
/// advice.
pub fn an_in_stream_quota_error_keeps_the_codes_advice_test() {
  llm_wire.advise(failure(
    message.Google,
    error.Provider(Some("RESOURCE_EXHAUSTED"), "Quota exceeded"),
  ))
  |> should.equal(llm_wire.RetryAdvice(llm_wire.MayHelp, llm_wire.Backoff))
}

pub fn google_per_day_quota_will_not_help_test() {
  google_quota(
    quota_failure(
      "{\"quotaId\":\"GenerateRequestsPerDayPerProjectPerModel-FreeTier\"}",
    ),
    None,
  )
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.WillNotHelpUnchanged,
    llm_wire.Backoff,
  ))
}

pub fn google_per_minute_quota_may_help_after_its_retry_delay_test() {
  google_quota(
    quota_failure(
      "{\"quotaId\":\"GenerateRequestsPerMinutePerProjectPerModel\"}",
    )
      <> ","
      <> "{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"1.5s\"}",
    None,
  )
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.MayHelp,
    llm_wire.ProviderDelay(duration.milliseconds(1500)),
  ))
}

pub fn google_retry_after_takes_precedence_over_retry_info_test() {
  google_quota(retry_info, Some(duration.seconds(3)))
  |> should.equal(llm_wire.RetryAdvice(
    llm_wire.MayHelp,
    llm_wire.ProviderDelay(duration.seconds(3)),
  ))
}

pub fn google_malformed_quota_details_change_nothing_test() {
  let malformed = [
    "",
    "42",
    "{\"retryDelay\":\"27s\"}",
    "{\"@type\":\"type.googleapis.com/google.rpc.QuotaFailure\",\"violations\":\"0\"}",
    quota_failure("{\"quotaId\":7}"),
    "{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"soon\"}",
    "{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"-5s\"}",
    "{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":27}",
    // A per-day quota named in another detail type is not read.
    "{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"quotaId\":\"PerDay\"}",
  ]
  list.each(malformed, fn(details) {
    google_quota(details, None)
    |> should.equal(llm_wire.RetryAdvice(llm_wire.MayHelp, llm_wire.Backoff))
  })
  // The message prose names PerDay and a zero limit; a body that is not JSON
  // or has no details keeps the code's advice.
  list.each(
    [
      "not json",
      "{\"error\":{\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"PerDay limit: 0\"}}",
    ],
    fn(body) {
      llm_wire.advise(failure(
        message.Google,
        error.Status(
          429,
          Some("RESOURCE_EXHAUSTED"),
          None,
          error.WholeBody(body),
          None,
        ),
      ))
      |> should.equal(llm_wire.RetryAdvice(llm_wire.MayHelp, llm_wire.Backoff))
    },
  )
}

pub fn quota_details_are_read_only_from_google_test() {
  let body =
    "{\"error\":{\"details\":["
    <> quota_failure(
      "{\"quotaId\":\"GenerateRequestsPerDayPerProjectPerModel\"}",
    )
    <> "]}}"
  llm_wire.advise(failure(
    message.OpenAI,
    error.Status(
      429,
      Some("RESOURCE_EXHAUSTED"),
      None,
      error.WholeBody(body),
      None,
    ),
  )).prospect
  |> should.equal(llm_wire.MayHelp)
}

const cut_quota =
  "{\"error\": {\"message\": \"Quota \\u00e9 🚀\", \"n\": -1.5e3, \"param\": null, \"code\": \"insufficient_quota\"}}"

/// The whole error arrived and the connection then broke. A code that nobody
/// knows says as little as none, and a known one still decides.
pub fn a_cut_429_with_an_unknown_code_is_unknown_test() {
  let cut = fn(code) {
    let body = "{\"error\":{\"code\":\"" <> code <> "\"}}"
    error.Status(429, Some(code), None, error.CutBody(body), None)
  }
  assert prospect(message.OpenAI, cut("future_code")) == llm_wire.Unknown
  assert prospect(message.OpenAI, cut("rate_limit_exceeded"))
    == llm_wire.MayHelp
  assert prospect(message.OpenAI, cut("insufficient_quota"))
    == llm_wire.WillNotHelpUnchanged
}

/// Wherever a 429's body is cut, its code cannot be read, so the advice does
/// not claim that a retry may help.
pub fn a_429_cut_anywhere_is_unknown_test() {
  let characters = string.to_graphemes(cut_quota)
  list.take(characters, list.length(characters) - 1)
  |> list.scan("", string.append)
  |> list.append(["", "<html>", "slow down", "[1"])
  |> list.each(fn(arrived) {
    let cut = error.Status(429, None, None, error.CutBody(arrived), None)
    list.each([message.OpenAI, message.Anthropic, message.Google], fn(provider) {
      assert prospect(provider, cut) == llm_wire.Unknown as arrived
    })
    // The code of a custom provider is never judged, cut or whole.
    assert prospect(message.Custom("c"), cut) == llm_wire.MayHelp
    // Only a 429 can be either.
    let busy = error.Status(503, None, None, error.CutBody(arrived), None)
    assert prospect(message.OpenAI, busy) == llm_wire.MayHelp
  })
}

/// The text does not decide: the same one in a whole body may help.
pub fn a_429_with_a_whole_or_unread_body_may_help_test() {
  let bodies = ["", "{}", "{\"error\": {}}", "{\"err", "<html>", "[1"]
  [error.UnreadBody, ..list.map(bodies, error.WholeBody)]
  |> list.each(fn(body) {
    let limited = error.Status(429, None, None, body, None)
    assert prospect(message.OpenAI, limited) == llm_wire.MayHelp
      as string.inspect(body)
  })
}

/// All of the JSON can arrive before the connection breaks. What it says then
/// counts.
pub fn a_cut_body_with_a_readable_code_is_judged_by_it_test() {
  let code = Some("insufficient_quota")
  let cut = error.Status(429, code, None, error.CutBody(cut_quota), None)
  assert prospect(message.OpenAI, cut) == llm_wire.WillNotHelpUnchanged
}
