import gleam/bit_array
import gleam/http
import gleam/http/request as http_request
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import http_gun
import http_gun/destination
import json/blueprint/codec
import json/blueprint/value.{type Value}
import llm_wire
import llm_wire/classify/protocol
import llm_wire/classify/question
import llm_wire/error
import llm_wire/internal/classification/wire as json_wire
import llm_wire/internal/endpoint
import llm_wire/internal/http_client
import llm_wire/internal/json_value
import llm_wire/internal/observe
import llm_wire/internal/stream_types
import llm_wire/limit
import llm_wire/message
import llm_wire/telemetry

pub opaque type Wire {
  Wire(
    provider: message.Provider,
    endpoint: String,
    request_bytes: Int,
    response_bytes: Int,
    encode: fn(String, Value, List(#(String, protocol.QuestionView))) ->
      Result(String, error.PrepareError),
    decode: fn(String) -> Decoded,
  )
}

/// What a wire reads from a 200 reply. The usage stands beside the result, so
/// a wire that refuses a reply still says what the reply cost.
pub type Decoded {
  Decoded(reply: Result(Reply, error.Error), usage: Option(message.Usage))
}

pub type Reply {
  Reply(model: String, answers: List(#(String, protocol.Answer)))
}

type Auth {
  ApiKey(reveal: fn() -> String)
  Headers(reveal: fn() -> List(#(String, String)))
}

pub opaque type Config {
  Config(
    auth: Auth,
    endpoint: Option(String),
    timeout: Duration,
    request_bytes: Int,
    response_bytes: Int,
  )
}

pub opaque type Request(a) {
  Request(model: String, state: Value, questions: question.Batch(a))
}

pub opaque type Prepared(a) {
  Prepared(
    wire: Wire,
    config: Config,
    request: Request(a),
    body: String,
    http: http_request.Request(Nil),
  )
}

pub type Outcome(a) {
  Outcome(
    answer: a,
    requested_model: String,
    resolved_model: String,
    usage: Option(message.Usage),
    request_json: String,
    response_json: String,
    state: Value,
  )
}

pub fn wire(
  provider: message.Provider,
  endpoint: String,
  encode: fn(String, Value, List(#(String, protocol.QuestionView))) ->
    Result(String, error.PrepareError),
  decode: fn(String) -> Decoded,
) -> Wire {
  Wire(
    provider:,
    endpoint:,
    request_bytes: 1_048_576,
    response_bytes: 1_048_576,
    encode:,
    decode:,
  )
}

pub fn config(reveal: fn() -> String) -> Config {
  Config(ApiKey(reveal), None, duration.seconds(600), 1_048_576, 1_048_576)
}

pub fn with_headers(
  config: Config,
  headers: fn() -> List(#(String, String)),
) -> Config {
  Config(..config, auth: Headers(headers))
}

pub fn with_endpoint(config: Config, endpoint: String) -> Config {
  Config(..config, endpoint: Some(endpoint))
}

pub fn with_receipt_request_limit(wire: Wire, bytes: Int) -> Wire {
  Wire(..wire, request_bytes: bytes)
}

pub fn with_receipt_response_limit(wire: Wire, bytes: Int) -> Wire {
  Wire(..wire, response_bytes: bytes)
}

pub fn with_timeout(config: Config, timeout: Duration) -> Config {
  Config(..config, timeout:)
}

pub fn with_request_limit(config: Config, bytes: Int) -> Config {
  Config(..config, request_bytes: bytes)
}

pub fn with_response_limit(config: Config, bytes: Int) -> Config {
  Config(..config, response_bytes: bytes)
}

pub fn request(
  model: String,
  state: Value,
  questions: question.Batch(a),
) -> Request(a) {
  Request(model:, state:, questions:)
}

pub fn prepare(
  wire: Wire,
  config: Config,
  request: Request(a),
) -> Result(Prepared(a), error.PrepareError) {
  use Nil <- result.try(compatible_limit(
    config.request_bytes,
    wire.request_bytes,
    limit.RequestBytes,
  ))
  use Nil <- result.try(compatible_limit(
    config.response_bytes,
    wire.response_bytes,
    limit.ResponseBodyBytes,
  ))
  use http <- result.try(
    endpoint.complete(
      option.unwrap(config.endpoint, wire.endpoint),
      plaintext_hosts: ["127.0.0.1", "localhost", "::1"],
    ),
  )
  use Nil <- result.try(case string.trim(request.model) {
    "" -> Error(error.InvalidSetting(error.Model, "must be nonempty"))
    _ -> Ok(Nil)
  })
  use Nil <- result.try(case duration.to_milliseconds(config.timeout) <= 0 {
    True ->
      Error(error.InvalidSetting(
        error.TimeoutSetting(error.WholeCall),
        "must be positive",
      ))
    False -> Ok(Nil)
  })
  use state <- result.try(
    json_wire.content(request.state)
    |> result.map_error(fn(problem) {
      error.InvalidRequest(
        error.InvalidClassificationContent(json_wire.describe_error(problem)),
      )
    }),
  )
  use body <- result.try(wire.encode(
    request.model,
    state,
    question.definitions(request.questions),
  ))
  use Nil <- result.try(check_request_size(body, config.request_bytes))
  use _ <- result.try(
    json_wire.parse(body)
    |> result.map_error(fn(problem) {
      error.InvalidRequest(
        error.InvalidClassificationContent(json_wire.describe_error(problem)),
      )
    }),
  )
  use Nil <- result.try(validate_auth(config.auth))
  Ok(Prepared(wire, config, request, body, http_request.set_body(http, Nil)))
}

fn check_request_size(
  body: String,
  bytes: Int,
) -> Result(Nil, error.PrepareError) {
  case bit_array.byte_size(bit_array.from_string(body)) > bytes {
    True ->
      Error(error.RequestTooLarge(
        limit.RequestBytes,
        bytes,
        bit_array.byte_size(bit_array.from_string(body)),
      ))
    False -> Ok(Nil)
  }
}

fn check_response_size(body: String, bytes: Int) -> Result(Nil, error.Error) {
  case bit_array.byte_size(bit_array.from_string(body)) > bytes {
    True ->
      Error(error.LimitExceeded(
        limit.ResponseBodyBytes,
        bytes,
        bit_array.byte_size(bit_array.from_string(body)),
      ))
    False -> Ok(Nil)
  }
}

/// Only the transport and redacting fixture builder reveal headers.
pub fn http_request(prepared: Prepared(a)) -> http_request.Request(BitArray) {
  let request =
    prepared.http
    |> http_request.set_method(http.Post)
    |> http_request.set_header("content-type", "application/json")
    |> http_request.set_header("accept", "application/json")
    |> http_request.set_header("accept-encoding", "identity")
    |> http_request.set_body(bit_array.from_string(prepared.body))
  list_headers(request, headers(prepared.config.auth))
}

fn list_headers(
  request: http_request.Request(a),
  headers: List(#(String, String)),
) -> http_request.Request(a) {
  case headers {
    [] -> request
    [#(key, value), ..rest] ->
      list_headers(http_request.set_header(request, key, value), rest)
  }
}

pub fn run(
  client: http_gun.Client,
  prepared: Prepared(a),
) -> Result(Outcome(a), llm_wire.Failure) {
  let config = prepared.config
  let context =
    observe.Context(
      observe.new_call_id(),
      http_gun.correlation(client),
      message.provider_name(prepared.wire.provider),
    )
  observe.emit(context, telemetry.Started, telemetry.Accepted)
  let client = http_gun.with_timeout(client, config.timeout)
  let client = case prepared.http.scheme {
    http.Https -> client
    http.Http ->
      http_gun.with_destination(
        client,
        destination.default()
          |> destination.allow_loopback
          |> destination.allow_private
          |> destination.with_plaintext(destination.PlaintextToLoopbackOnly),
      )
  }
  let outcome = {
    use body <- result.try(
      http_client.exchange(
        client,
        http_request(prepared),
        context,
        config.response_bytes,
      )
      |> result.map_error(fn(broken) {
        llm_wire.failure(
          broken.error,
          broken.delivery,
          stream_types.nothing_observed,
          prepared.wire.provider,
        )
      }),
    )
    // The reply was read, so its tokens were spent, whatever it says.
    let refused = fn(problem, usage) {
      llm_wire.failure(
        problem,
        stream_types.ResponseCompleted,
        stream_types.Observed(..stream_types.nothing_observed, usage:),
        prepared.wire.provider,
      )
    }
    use body <- result.try(
      bit_array.to_string(body)
      |> result.replace_error(refused(
        error.Protocol("classification response is not UTF-8"),
        None,
      )),
    )
    let decoded = decode_body(prepared.wire.decode, body)
    use reply <- result.try(
      decoded.reply |> result.map_error(refused(_, decoded.usage)),
    )
    use answer <- result.map(
      question.decode(prepared.request.questions, reply.answers)
      |> result.map_error(fn(problem) {
        refused(error.Protocol(question.describe_error(problem)), decoded.usage)
      }),
    )
    Outcome(
      answer,
      prepared.request.model,
      reply.model,
      decoded.usage,
      prepared.body,
      body,
      prepared.request.state,
    )
  }
  observe.emit(context, telemetry.Terminal, case outcome {
    Ok(_) -> telemetry.Answered
    Error(_) -> telemetry.Failed
  })
  observe.emit(context, telemetry.Cleanup, telemetry.TransportClosed)
  outcome
}

/// Retained evidence is reconstructed without credentials or I/O. Capture
/// only the wire's pure projection functions, never its header closure.
pub fn receipt_codec(
  wire: Wire,
  questions: question.Batch(a),
) -> codec.Codec(Outcome(a)) {
  let encode_request = wire.encode
  let decode_response = wire.decode
  let request_bytes = wire.request_bytes
  let response_bytes = wire.response_bytes
  let restore = fn(model, state, request, response) {
    use Nil <- result.try(
      check_request_size(request, request_bytes)
      |> result.map_error(json_wire.PreparationFailed),
    )
    use Nil <- result.try(
      check_response_size(response, response_bytes)
      |> result.map_error(json_wire.ResponseFailed),
    )
    // Every wire receives the same state kinds as live preparation admits.
    use checked_state <- result.try(json_wire.content(state))
    use expected <- result.try(
      encode_request(model, checked_state, question.definitions(questions))
      |> result.map_error(json_wire.PreparationFailed),
    )
    use Nil <- result.try(
      check_request_size(expected, request_bytes)
      |> result.map_error(json_wire.PreparationFailed),
    )
    use sent <- result.try(json_wire.parse(request))
    use expected <- result.try(json_wire.parse(expected))
    use Nil <- result.try(json_wire.require(
      json_value.canonical(sent) == json_value.canonical(expected),
      "saved classifier questions differ from the deployed batch",
    ))
    let decoded = decode_body(decode_response, response)
    use reply <- result.try(
      decoded.reply |> result.map_error(json_wire.ResponseFailed),
    )
    use answer <- result.map(
      question.decode(questions, reply.answers)
      |> result.map_error(fn(problem) {
        json_wire.InvalidValue(question.describe_error(problem))
      }),
    )
    Outcome(answer, model, reply.model, decoded.usage, request, response, state)
  }
  codec.custom(
    encode: fn(receipt: Outcome(a)) {
      use reconstructed <- result.try(
        restore(
          receipt.requested_model,
          receipt.state,
          receipt.request_json,
          receipt.response_json,
        )
        |> result.map_error(fn(problem) {
          codec.encode_failure(json_wire.describe_error(problem))
        }),
      )
      use Nil <- result.map(
        json_wire.require(
          reconstructed == receipt,
          "native classifier receipt differs from its protocol evidence",
        )
        |> result.map_error(fn(problem) {
          codec.encode_failure(json_wire.describe_error(problem))
        }),
      )
      value.Array([
        value.String("llm.classification.receipt.v1"),
        value.String(receipt.requested_model),
        receipt.state,
        value.String(receipt.request_json),
        value.String(receipt.response_json),
      ])
    },
    decode: fn(saved) {
      let decoded = case saved {
        value.Array([
          value.String("llm.classification.receipt.v1"),
          value.String(model),
          state,
          value.String(request),
          value.String(response),
        ]) -> restore(model, state, request, response)
        // Original TypeSafe bridge receipts have no separate model or state.
        value.Array([
          value.String("fabric.typesafe.receipt.v1"),
          value.String(request),
          value.String(response),
        ]) -> {
          use Nil <- result.try(
            check_request_size(request, request_bytes)
            |> result.map_error(json_wire.PreparationFailed),
          )
          use fields <- result.try(
            json_wire.parse(request) |> result.try(json_wire.object),
          )
          use model <- result.try(
            json_wire.required(fields, "model") |> result.try(json_wire.text),
          )
          use state <- result.try(json_wire.required(fields, "state"))
          restore(model, state, request, response)
        }
        _ -> Error(json_wire.InvalidValue("invalid classifier receipt format"))
      }
      decoded
      |> result.map_error(fn(problem) {
        codec.decode_failure(json_wire.describe_error(problem))
      })
    },
    schema: None,
  )
}

fn compatible_limit(
  live: Int,
  receipt: Int,
  kind: limit.Limit,
) -> Result(Nil, error.PrepareError) {
  case live > 0 && receipt > 0 && live <= receipt {
    True -> Ok(Nil)
    False ->
      Error(error.InvalidSetting(
        error.LimitSetting(kind),
        "live and receipt limits must be positive; live limit must not exceed the fixed receipt limit",
      ))
  }
}

fn validate_auth(auth: Auth) -> Result(Nil, error.PrepareError) {
  case auth {
    Headers(_) -> Ok(Nil)
    ApiKey(reveal) -> {
      let key = reveal()
      case
        key != ""
        && list.all(string.to_utf_codepoints(key), fn(c) {
          let n = string.utf_codepoint_to_int(c)
          n > 32 && n < 127
        })
      {
        True -> Ok(Nil)
        False ->
          Error(error.InvalidSetting(
            error.ApiKey,
            "must be nonempty visible ASCII",
          ))
      }
    }
  }
}

fn headers(auth: Auth) -> List(#(String, String)) {
  case auth {
    Headers(reveal) -> reveal()
    ApiKey(reveal) -> [#("authorization", "Bearer " <> reveal())]
  }
}

fn decode_body(decode: fn(String) -> Decoded, body: String) -> Decoded {
  case json_wire.parse(body) {
    Ok(_) -> admit_decoded(decode(body))
    Error(problem) ->
      Decoded(Error(error.Protocol(json_wire.describe_error(problem))), None)
  }
}

/// Counts below zero are no counts, so they are not passed on.
fn admit_decoded(decoded: Decoded) -> Decoded {
  let negative = case decoded.usage {
    None -> False
    Some(usage) ->
      usage.input_tokens < 0
      || usage.output_tokens < 0
      || usage.total_tokens < 0
      || option.unwrap(usage.thought_tokens, 0) < 0
      || option.unwrap(usage.cache_read_tokens, 0) < 0
      || option.unwrap(usage.cache_write_tokens, 0) < 0
  }
  case negative, decoded.reply {
    True, Ok(_) ->
      Decoded(Error(error.Protocol("negative classifier token usage")), None)
    True, Error(_) -> Decoded(..decoded, usage: None)
    False, Ok(reply) ->
      case string.trim(reply.model) {
        "" ->
          Decoded(
            ..decoded,
            reply: Error(error.Protocol("empty classifier response model")),
          )
        _ -> decoded
      }
    False, Error(_) -> decoded
  }
}
