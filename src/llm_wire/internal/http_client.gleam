//// Runs one prepared call over the application's HTTP Gun client. `open` feeds
//// a streamed response into the call's owner; `exchange` reads a whole reply.

import gleam/bit_array
import gleam/erlang/process
import gleam/http
import gleam/http/request.{type Request}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import http_gun
import http_gun/body
import http_gun/cancellation
import http_gun/config as http_config
import http_gun/deadline
import http_gun/destination
import http_gun/error as http_error
import llm_wire/error
import llm_wire/internal/api
import llm_wire/internal/observe
import llm_wire/internal/owner
import llm_wire/internal/retry_after
import llm_wire/internal/stream_types.{type Broken, Broken}
import llm_wire/limit
import llm_wire/telemetry

type Control {
  More
  Stop
  /// The outcome is latched at the provider terminal: read the rest of the
  /// body within the trailing-read bound, then leave the HTTP scope.
  ReadToEnd
}

/// How the worker left the response body, reported to the owner only once
/// the HTTP scope has exited, so the body has ended or been closed.
type Left {
  /// The body ended while the owner was still reading it.
  BodyEnded
  /// The owner asked to read to the end; the body ended or was cut.
  TrailingReadDone
  /// The owner needs no message: the worker already reported to it, or the
  /// owner stopped the read itself.
  Reported
}

/// Opens the call. The call's whole-call budget replaces the client's
/// request timeout, so a long stream is not cut by the client's default,
/// while an explicit client deadline remains a ceiling.
/// The client's idle timeout is lifted because the owner runs the first-token and
/// idle-gap timers. A plaintext endpoint is narrowed to loopback addresses
/// by HTTP Gun's destination policy, so credentials never cross a network
/// in clear text.
pub fn open(
  client: http_gun.Client,
  prepared: api.PreparedCall,
  setup: owner.Setup,
) -> Result(owner.Stream, Nil) {
  let budget = deadline.after(duration.milliseconds(setup.timeouts.whole_call))
  let client =
    client
    |> http_gun.with_idle_timeout(http_config.Infinity)
    |> plaintext_rule(api.scheme(prepared))
  owner.start(setup, remaining_ms(budget), fn(stream) {
    start(client, prepared, budget, stream, setup)
  })
}

fn remaining_ms(budget: deadline.Deadline) -> Int {
  duration.to_milliseconds(deadline.remaining(budget))
}

fn plaintext_rule(
  client: http_gun.Client,
  scheme: http.Scheme,
) -> http_gun.Client {
  case scheme {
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
}

fn start(
  client: http_gun.Client,
  prepared: api.PreparedCall,
  budget: deadline.Deadline,
  stream: owner.Stream,
  setup: owner.Setup,
) -> owner.TransportPort {
  let ready = process.new_subject()
  // Created in the semantic owner: abnormal owner death terminates this worker.
  let worker =
    process.spawn(fn() {
      cancellation.with_token(fn(token) {
        let control = process.new_subject()
        process.send(ready, #(control, token))
        case process.receive(control, remaining_ms(budget)) {
          Ok(More) -> {
            // Keep the caller's absolute deadline. Compute the remaining
            // whole-call timeout after setup, immediately before HTTP dispatch.
            let call =
              client
              |> http_gun.with_timeout(deadline.remaining(budget))
              |> http_gun.with_cancellation(token)
            let outcome =
              http_gun.with_response(
                call,
                api.http_request(prepared),
                fn(failure) { failure },
                fn(response) {
                  let refused = error_reply(response.status, response.headers)
                  owner.request_was_sent(stream, refused)
                  case refused, validate_headers(response.headers) {
                    Some(_), _ -> {
                      let #(Nil, ending) =
                        error_body(
                          response.body,
                          setup.limits.error_body_bytes_limit,
                          Nil,
                          fn(_, bytes) { owner.feed_error_body(stream, bytes) },
                        )
                      case ending {
                        Ok(Nil) -> owner.error_reply_ended(stream)
                        Error(Broken(problem, delivery)) ->
                          owner.feed_failure(stream, problem, delivery)
                      }
                      Reported
                    }
                    None, Ok(Nil) -> read(response.body, control, stream, setup)
                    None, Error(problem) -> {
                      owner.feed_failure(
                        stream,
                        problem,
                        stream_types.ResponseCompleted,
                      )
                      Reported
                    }
                  }
                  |> Ok
                },
              )
            // The scope has exited: the body has ended or been closed.
            case outcome {
              Ok(BodyEnded) -> owner.feed_eof(stream)
              Ok(TrailingReadDone) -> owner.body_released(stream)
              Ok(Reported) -> Nil
              Error(failure) -> fail(stream, failure)
            }
          }
          Ok(Stop) | Ok(ReadToEnd) -> Nil
          Error(Nil) ->
            owner.feed_failure(
              stream,
              error.DeadlineExceeded(error.WholeCall),
              stream_types.NoRequestSent,
            )
        }
      })
    })
  case process.receive(ready, 1000) {
    Ok(#(control, token)) ->
      owner.TransportPort(
        request_more: fn() { process.send(control, More) },
        read_to_end: fn() { process.send(control, ReadToEnd) },
        close: fn() {
          cancellation.cancel(token)
          process.send(control, Stop)
        },
      )
    Error(Nil) -> {
      // Unlink first: the kill must end the worker alone, so that the owner
      // lives to report the failure below.
      process.unlink(worker)
      process.kill(worker)
      owner.feed_failure(stream, error.Stopped, stream_types.NoRequestSent)
      owner.TransportPort(fn() { Nil }, fn() { Nil }, fn() { Nil })
    }
  }
}

// The owner runs its own timers and cancels the token, which ends a blocked
// read, when one of them fires.
fn read(
  source: body.Body,
  control: process.Subject(Control),
  stream: owner.Stream,
  setup: owner.Setup,
) -> Left {
  case body.next(source) {
    Ok(body.Chunk(bytes)) ->
      case bit_array.byte_size(bytes) > setup.limits.chunk_bytes_limit {
        True -> {
          owner.feed_failure(
            stream,
            error.LimitExceeded(
              limit.ChunkBytes,
              setup.limits.chunk_bytes_limit,
              bit_array.byte_size(bytes),
            ),
            stream_types.MayHaveReachedProvider,
          )
          Reported
        }
        False -> {
          owner.feed_chunk(stream, bytes)
          case process.receive_forever(control) {
            More -> read(source, control, stream, setup)
            Stop -> Reported
            ReadToEnd -> {
              let bound =
                deadline.after(duration.milliseconds(owner.trailing_read_ms))
              read_to_end(source, bound, 0, setup.limits.chunk_bytes_limit)
            }
          }
        }
      }
    Ok(body.End(_)) -> BodyEnded
    Error(failure) -> {
      fail(stream, failure)
      Reported
    }
  }
}

/// Reads and discards the rest of the body until it ends, the deadline set
/// when reading started passes, the trailing bytes exceed their bound or a
/// chunk exceeds `chunk_limit`, or the read fails. HTTP Gun's request
/// deadline also fails the read. Leaving the scope then ends or closes the
/// body; the latched outcome stands either way.
fn read_to_end(
  source: body.Body,
  bound: deadline.Deadline,
  bytes_read: Int,
  chunk_limit: Int,
) -> Left {
  let left = deadline.remaining(bound)
  let waited = case duration.to_milliseconds(left) > 0 {
    True -> body.next_within(source, left)
    False -> Ok(None)
  }
  case waited {
    Ok(Some(body.Chunk(bytes))) -> {
      let size = bit_array.byte_size(bytes)
      let total = bytes_read + size
      case size > chunk_limit || total > owner.trailing_read_bytes {
        True -> TrailingReadDone
        False -> read_to_end(source, bound, total, chunk_limit)
      }
    }
    Ok(Some(body.End(_))) | Ok(None) | Error(_) -> TrailingReadDone
  }
}

/// Reads the body of an error reply, up to `limit_bytes`, and folds each part
/// that arrives into `state`. An error says why the body is not whole.
fn error_body(
  source: body.Body,
  limit_bytes: Int,
  state: a,
  add: fn(a, BitArray) -> a,
) -> #(a, Result(Nil, Broken)) {
  error_body_loop(source, limit_bytes, limit_bytes, state, add)
}

fn error_body_loop(
  source: body.Body,
  limit_bytes: Int,
  left: Int,
  state: a,
  add: fn(a, BitArray) -> a,
) -> #(a, Result(Nil, Broken)) {
  case body.next(source) {
    Ok(body.End(_)) -> #(state, Ok(Nil))
    Ok(body.Chunk(bytes)) -> {
      let size = bit_array.byte_size(bytes)
      case bytes {
        <<fits:bytes-size(left), _, _:bits>> -> {
          let measured = limit_bytes - left + size
          #(
            add(state, fits),
            Error(Broken(
              error.LimitExceeded(limit.ErrorBodyBytes, limit_bytes, measured),
              stream_types.MayHaveReachedProvider,
            )),
          )
        }
        _ ->
          error_body_loop(
            source,
            limit_bytes,
            left - size,
            add(state, bytes),
            add,
          )
      }
    }
    Error(failure) -> #(state, Error(broken(failure)))
  }
}

fn validate_headers(
  headers: List(#(String, String)),
) -> Result(Nil, error.Error) {
  let media =
    header(headers, "content-type")
    |> string.split(";")
    |> list.first
    |> result.unwrap("")
    |> string.trim
    |> string.lowercase
  case media, header(headers, "content-encoding") |> string.lowercase {
    "text/event-stream", "" | "text/event-stream", "identity" -> Ok(Nil)
    "text/event-stream", _ ->
      Error(error.Protocol("Compressed responses are not accepted"))
    _, _ -> Error(error.Protocol("Response is not text/event-stream"))
  }
}

fn header(headers: List(#(String, String)), name: String) -> String {
  headers
  |> list.find(fn(h) { string.lowercase(h.0) == name })
  |> result.map(fn(h) { h.1 })
  |> result.unwrap("")
}

fn broken(failure: http_error.Failure) -> Broken {
  Broken(wire_error(failure), case http_error.evidence(failure) {
    http_error.NotSent -> stream_types.NoRequestSent
    http_error.MaybeSent -> stream_types.MayHaveReachedProvider
  })
}

fn fail(stream: owner.Stream, failure: http_error.Failure) -> Nil {
  let Broken(problem, delivery) = broken(failure)
  owner.feed_failure(stream, problem, delivery)
}

/// Runs one call whose reply is read whole, as in classification and
/// transcription, and returns the body of a 200. An error reply is read as in
/// generation, so its failure holds the same facts.
pub fn exchange(
  client: http_gun.Client,
  request: Request(BitArray),
  context: observe.Context,
  response_limit: Int,
) -> Result(BitArray, Broken) {
  use response <- http_gun.with_response(client, request, broken)
  observe.emit(context, telemetry.RequestSent, telemetry.ResponseStarted)
  case error_reply(response.status, response.headers) {
    None ->
      body.collect(response.body, response_limit)
      |> result.map(fn(collected) { collected.bytes })
      |> result.map_error(broken)
    Some(reply) -> {
      let #(arrived, ending) =
        error_body(
          response.body,
          limit.default(limit.ErrorBodyBytes),
          <<>>,
          bit_array.append,
        )
      let reply = stream_types.ErrorReply(..reply, body: arrived)
      Error(case ending {
        Ok(Nil) -> stream_types.error_status(reply, error.WholeBody)
        Error(broken) -> stream_types.reported(broken, Some(reply))
      })
    }
  }
}

fn error_reply(
  status: Int,
  headers: List(#(String, String)),
) -> Option(stream_types.ErrorReply) {
  case status {
    200 -> None
    _ ->
      Some(
        stream_types.ErrorReply(
          status:,
          retry_after: retry_after.from_headers(headers),
          body: <<>>,
        ),
      )
  }
}

/// HTTP Gun's request timeout is the call's whole-call budget, which this
/// module sets, and its cancellation is the call's. Its limit on a response body
/// is the call's own, which `exchange` passes it, or the one that the
/// application set on its client. Every other failure keeps HTTP Gun's opaque
/// `Failure`, a passed deadline of the application's client included.
pub fn wire_error(failure: http_error.Failure) -> error.Error {
  case http_error.reason(failure) {
    http_error.RequestTimeout -> error.DeadlineExceeded(error.WholeCall)
    http_error.Cancelled -> error.Cancelled
    http_error.LimitExceeded(http_error.ResponseBodyBytes, most, observed) ->
      error.LimitExceeded(limit.ResponseBodyBytes, most, observed)
    _ -> error.Http(failure)
  }
}
