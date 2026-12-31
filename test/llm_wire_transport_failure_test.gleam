import gleeunit/should
import http_gun/error as http_error
import llm_wire/error
import llm_wire/internal/http_client
import llm_wire/limit

/// LLM Wire sets the request timeout itself, from the call's own budget.
pub fn the_request_timeout_is_the_whole_call_budget_test() {
  http_client.wire_error(http_error.new(
    http_error.RequestTimeout,
    http_error.MaybeSent,
  ))
  |> should.equal(error.DeadlineExceeded(error.WholeCall))
}

/// A deadline is the application's. No setter of LLM Wire moves it.
pub fn a_passed_deadline_of_the_client_stays_an_http_failure_test() {
  let passed = http_error.new(http_error.DeadlineExceeded, http_error.MaybeSent)
  http_client.wire_error(passed) |> should.equal(error.Http(passed))
}

pub fn diagnostic_text_does_not_determine_failure_category_test() {
  // Another timeout is not the call's whole-call deadline. The error now
  // carries HTTP Gun's opaque failure itself, not only its reason.
  let idle = http_error.new(http_error.IdleTimeout, http_error.NotSent)
  http_client.wire_error(idle) |> should.equal(error.Http(idle))
  let refused =
    http_error.new(
      http_error.ConnectionFailed(http_error.ConnectionRefused),
      http_error.NotSent,
    )
  let assert error.Http(failure) = http_client.wire_error(refused)
  http_error.reason(failure)
  |> should.equal(http_error.ConnectionFailed(http_error.ConnectionRefused))
}

/// Only the limit on a reply's size has a setter in LLM Wire. HTTP Gun's other
/// limits are the application's own.
pub fn only_the_response_limit_is_a_limit_of_llm_wire_test() {
  let over = fn(kind) {
    http_error.new(http_error.LimitExceeded(kind, 8, 9), http_error.MaybeSent)
  }
  assert http_client.wire_error(over(http_error.ResponseBodyBytes))
    == error.LimitExceeded(limit.ResponseBodyBytes, 8, 9)
  let buffered = over(http_error.BufferedBytes)
  assert http_client.wire_error(buffered) == error.Http(buffered)
}
