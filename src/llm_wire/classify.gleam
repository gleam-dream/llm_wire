//// Bounded, typed classification beside chat generation.
////
//// Build questions with `classify/question`, prepare without I/O, then run
//// through your application-owned HTTP Gun client. TypeSafe System One is
//// the first wire. `wire` accepts another provider's encoding and decoding;
//// transport, limits, failures and correlated telemetry stay shared.
//// Confidence is provider concentration evidence, not answer correctness.

import gleam/option.{type Option}
import gleam/time/duration.{type Duration}
import http_gun
import json/blueprint/codec
import json/blueprint/value.{type Value}
import llm_wire
import llm_wire/classify/protocol
import llm_wire/classify/question
import llm_wire/error
import llm_wire/internal/classification/runtime
import llm_wire/internal/classification/typesafe
import llm_wire/message

pub type Config =
  runtime.Config

pub type Wire =
  runtime.Wire

pub type Request(a) =
  runtime.Request(a)

pub type Prepared(a) =
  runtime.Prepared(a)

pub type Outcome(a) =
  runtime.Outcome(a)

/// What a wire read from a reply: built with `decoded` or `undecodable`.
pub type Decoded =
  runtime.Decoded

/// The pure TypeSafe protocol, including stable receipt bounds.
pub fn typesafe() -> Wire {
  typesafe.wire()
}

/// Another wire projects the question vocabulary into its own protocol.
/// Both callbacks must be pure and must not capture credentials. The encoder
/// receives only text, object or array state. Shared JSON syntax and
/// duplicate-key checks precede decoding within the admitted byte allowance
/// and Blueprint's default nesting depth of 128. No value-count or
/// numeric-token limit is added here. The wire checks its own mandatory fields
/// and precise numbers before Float conversion; shared admission checks
/// candidate evidence against the authored questions. The decoder returns
/// `decoded`, or `undecodable` for a reply it refuses.
pub fn wire(
  provider: message.Provider,
  endpoint: String,
  encode: fn(String, Value, List(#(String, protocol.QuestionView))) ->
    Result(String, error.PrepareError),
  decode: fn(String) -> Decoded,
) -> Wire {
  runtime.wire(provider, endpoint, encode, decode)
}

/// The answers a wire read from a reply. `usage` is `None` when the provider
/// does not report it.
pub fn decoded(
  model: String,
  answers: List(#(String, protocol.Answer)),
  usage: Option(message.Usage),
) -> Decoded {
  runtime.Decoded(Ok(runtime.Reply(model, answers)), usage)
}

/// A reply that a wire cannot read. The call fails with
/// `error.Protocol(detail)`. The provider charged for the reply all the same:
/// `usage` is what the reply reports, and reaches the caller in the failure.
/// Pass `None` only when the reply does not say.
pub fn undecodable(detail: String, usage: Option(message.Usage)) -> Decoded {
  runtime.Decoded(Error(error.Protocol(detail)), usage)
}

/// Live settings contain no protocol. The key is a reveal closure and is
/// validated during preparation only after pure configuration admission.
pub fn config(reveal: fn() -> String) -> Config {
  runtime.config(reveal)
}

/// Replace Bearer authentication. The unused API key is never revealed.
pub fn with_headers(
  config: Config,
  headers: fn() -> List(#(String, String)),
) -> Config {
  runtime.with_headers(config, headers)
}

/// Stable request evidence allowance for this wire/operation version.
pub fn with_receipt_request_limit(wire: Wire, bytes: Int) -> Wire {
  runtime.with_receipt_request_limit(wire, bytes)
}

/// Stable response evidence allowance for this wire/operation version.
pub fn with_receipt_response_limit(wire: Wire, bytes: Int) -> Wire {
  runtime.with_receipt_response_limit(wire, bytes)
}

pub fn with_endpoint(config: Config, url: String) -> Config {
  runtime.with_endpoint(config, url)
}

/// Bound the whole call, from the send to the end of the reply. Default
/// `duration.seconds(600)`. It replaces the request timeout of the HTTP
/// client. The client's idle timeout, 30 s by default, still ends a call whose
/// provider sends nothing for that long.
pub fn with_timeout(config: Config, timeout: Duration) -> Config {
  runtime.with_timeout(config, timeout)
}

pub fn with_request_limit(config: Config, bytes: Int) -> Config {
  runtime.with_request_limit(config, bytes)
}

/// Bound the body of a successful reply, 1 MiB by default and at most the
/// wire's receipt limit. A larger one fails with
/// `error.LimitExceeded(limit.ResponseBodyBytes, ..)`. A smaller limit
/// on the HTTP client, set with `http_gun.with_body_limit`, applies too and
/// fails with the same error. An error reply is read up to the default of
/// `limit.ErrorBodyBytes`.
pub fn with_response_limit(config: Config, bytes: Int) -> Config {
  runtime.with_response_limit(config, bytes)
}

pub fn request(
  model: String,
  state: Value,
  questions: question.Batch(a),
) -> Request(a) {
  runtime.request(model, state, questions)
}

/// Reject incompatible live limits before revealing credentials or making I/O.
pub fn prepare(
  wire: Wire,
  config: Config,
  request: Request(a),
) -> Result(Prepared(a), error.PrepareError) {
  runtime.prepare(wire, config, request)
}

pub fn run(
  client: http_gun.Client,
  prepared: Prepared(a),
) -> Result(Outcome(a), llm_wire.Failure) {
  runtime.run(client, prepared)
}

/// A durable receipt codec captures only pure wire projections. It reads the
/// original bridge receipts as well as the provider-neutral receipt format.
/// The wire's fixed receipt request and response byte limits bound the saved
/// protocol evidence on encode and decode. The storage reader separately owns
/// the limit for the enclosing record, including escaping and stored state.
pub fn receipt_codec(
  wire: Wire,
  questions: question.Batch(a),
) -> codec.Codec(Outcome(a)) {
  runtime.receipt_codec(wire, questions)
}
