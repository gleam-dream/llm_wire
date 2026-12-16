//// Evidence for the allocation bounds LLM Wire inherits from its pinned
//// dependencies: response header blocks in Gun and Cowlib, and native JSON
//// decoding. Each server is a local adversary; no provider is called.

import fake_server
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import http_gun
import http_gun/config as http_config
import http_gun/error as http_error
import http_test_helpers
import json/blueprint/value
import llm_wire
import llm_wire/error
import llm_wire/limit
import llm_wire/message
import llm_wire/provider
import llm_wire_test_client as client

type Server

@external(erlang, "llm_wire_allocation_ffi", "serve_h1")
fn serve_h1(tls: Bool, response: BitArray) -> Int

@external(erlang, "llm_wire_allocation_ffi", "serve_h2")
fn serve_h2(frames: BitArray) -> #(Int, Server)

@external(erlang, "llm_wire_allocation_ffi", "goaway_code")
fn goaway_code(server: Server, timeout_ms: Int) -> Result(Int, Nil)

@external(erlang, "llm_wire_allocation_ffi", "within_heap")
fn within_heap(run: fn() -> a, max_words: Int) -> Bool

const mebibyte = 1_048_576

fn head_with_filler(filler_bytes: Int) -> BitArray {
  bit_array.from_string(
    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nX-Fill: "
    <> string.repeat("x", filler_bytes)
    <> "\r\nConnection: close\r\n\r\n",
  )
}

fn open(
  http: http_gun.Client,
  scheme: String,
  port: Int,
) -> Result(llm_wire.Stream(String), llm_wire.Failure) {
  client.open_stream(
    http,
    message.OpenAI,
    scheme,
    "127.0.0.1",
    port,
    "/v1",
    fn(c) { c },
    [],
  )
}

fn http_reason(
  opened: Result(llm_wire.Stream(String), llm_wire.Failure),
) -> http_error.Reason {
  let failure = case opened {
    Error(failure) -> failure
    Ok(stream) ->
      case llm_wire.next_within(stream, duration.seconds(5)) {
        Ok(llm_wire.Done(Error(failure))) -> failure
        other -> panic as string.inspect(other)
      }
  }
  let assert error.Http(http_failure) = failure.error
  http_error.reason(http_failure)
}

fn tls_config() -> http_config.Config {
  http_test_helpers.loopback_config()
  |> http_config.with_trust(http_config.CustomCa(
    "test/fixtures/llm-wire-test-ca.crt",
  ))
}

/// A complete 1 MiB header block written at once still reaches Gun in
/// transport-sized pieces. Gun refuses it once its accumulated head passes
/// its own block limit, before the block is complete, so HTTP Gun never
/// measures the parsed block.
pub fn h1_complete_mebibyte_header_block_is_refused_while_buffering_test() {
  use http <- http_test_helpers.with_client
  let port = serve_h1(False, head_with_filler(mebibyte))
  let reason = http_reason(open(http, "http", port))
  let assert http_error.RequestFailed(http_error.HeaderLimitReached) = reason
}

/// The production path is TLS: each delivery is at most one TLS record.
pub fn h1_tls_mebibyte_header_block_is_refused_while_buffering_test() {
  use http <- http_test_helpers.with_settings(tls_config())
  let port = serve_h1(True, head_with_filler(mebibyte))
  let reason = http_reason(open(http, "https", port))
  let assert http_error.RequestFailed(http_error.HeaderLimitReached) = reason
}

/// Below Gun's block limit the complete block is parsed first; HTTP Gun's
/// header byte limit then refuses it, having measured all of it.
pub fn h1_header_block_under_gun_limit_is_parsed_then_refused_test() {
  use http <- http_test_helpers.with_client
  let port = serve_h1(False, head_with_filler(64_000))
  let reason = http_reason(open(http, "http", port))
  let assert http_error.LimitExceeded(
    http_error.ResponseHeaderBytes,
    16_384,
    observed,
  ) = reason
  let assert True = observed > 64_000
}

/// Gun counts H1 header fields after parsing a block it has already bounded.
pub fn h1_header_count_over_limit_is_refused_test() {
  use http <- http_test_helpers.with_client
  let fields =
    int.range(from: 1, to: 151, with: [], run: fn(acc, i) { [i, ..acc] })
    |> list.map(fn(i) { "X-" <> int.to_string(i) <> ": v\r\n" })
    |> string.concat
  let port =
    serve_h1(
      False,
      bit_array.from_string(
        "HTTP/1.1 200 OK\r\n" <> fields <> "Connection: close\r\n\r\n",
      ),
    )
  let reason = http_reason(open(http, "http", port))
  let assert http_error.RequestFailed(http_error.HeaderLimitReached) = reason
}

fn h2_frame(kind: Int, flags: Int, stream: Int, payload: BitArray) -> BitArray {
  <<
    { bit_array.byte_size(payload) }:size(24),
    kind:size(8),
    flags:size(8),
    0:size(1),
    stream:size(31),
    payload:bits,
  >>
}

fn h2_goaway(frames: BitArray) -> Int {
  let config =
    http_test_helpers.loopback_config()
    |> http_config.with_protocol(http_config.RequireHttp2)
  use http <- http_test_helpers.with_settings(config)
  let #(port, server) = serve_h2(frames)
  let assert http_error.RequestFailed(_) = http_reason(open(http, "http", port))
  let assert Ok(code) = goaway_code(server, 5000)
  code
}

const frame_size_error = 6

const enhance_your_calm = 11

/// Cowlib rejects a frame from its 9-byte header when the declared length
/// exceeds the advertised maximum, so no payload is sent or buffered.
pub fn h2_oversized_frame_is_refused_from_its_header_test() {
  let header_only = <<
    16_385:size(24),
    1:size(8),
    4:size(8),
    0:size(1),
    1:size(31),
  >>
  let assert True = h2_goaway(header_only) == frame_size_error
}

/// HEADERS plus CONTINUATION fragments are appended only up to Cowlib's
/// fragmented-block limit; the third fragment passes it and is refused
/// before any HPACK decoding.
pub fn h2_fragmented_header_block_is_refused_at_its_size_limit_test() {
  // 16,000 bytes each: under the frame limit, over the block limit at three.
  let fragment = <<0:size(16_000 * 8)>>
  let frames =
    bit_array.concat([
      h2_frame(1, 0, 1, fragment),
      h2_frame(9, 0, 1, fragment),
      h2_frame(9, 0, 1, fragment),
    ])
  let assert True = h2_goaway(frames) == enhance_your_calm
}

/// HPACK decoding counts fields as it goes, and stops at HTTP Gun's count
/// plus one for :status, before the list of a longer block is built.
pub fn h2_header_count_is_refused_while_decoding_test() {
  let indexed_status_200 = <<0x88>>
  let block = bit_array.concat(list.repeat(indexed_status_200, 200))
  let assert True = h2_goaway(h2_frame(1, 5, 1, block)) == enhance_your_calm
}

fn filled(unit: String, open: String, close: String, bytes: Int) -> String {
  let count =
    { bytes - 2 } / { bit_array.byte_size(bit_array.from_string(unit)) + 1 }
  open <> string.join(list.repeat(unit, count), ",") <> close
}

/// Adversarial JSON shapes of about 1 MiB, the default event bound, chosen
/// for the most terms per input byte.
fn shapes(mebibyte: Int) -> List(#(String, String)) {
  [
    #("integers", filled("0", "[", "]", mebibyte)),
    #("floats", filled("1.0", "[", "]", mebibyte)),
    #("nulls", filled("null", "[", "]", mebibyte)),
    #("empty strings", filled("\"\"", "[", "]", mebibyte)),
    #("empty arrays", filled("[]", "[", "]", mebibyte)),
    #("empty objects", filled("{}", "[", "]", mebibyte)),
    #(
      "unique keys",
      "{"
        <> int.range(
        from: 0,
        to: mebibyte * 80_000 / 1_048_576,
        with: [],
        run: fn(acc, i) { ["\"" <> int.to_base36(i) <> "\":0", ..acc] },
      )
      |> string.join(",")
        <> "}",
    ),
    #("escapes", "\"" <> string.repeat("\\u00e9", mebibyte / 6) <> "\""),
    #(
      "nesting",
      string.repeat("[", mebibyte / 2) <> string.repeat("]", mebibyte / 2),
    ),
  ]
}

/// The standard decoder, used for provider events and error bodies, stays
/// within 16 heap words per input byte. Binaries live off-heap and, as
/// sub-binaries or unescaped copies, never exceed the input's bytes.
pub fn native_json_decoding_stays_within_16_words_per_byte_test() {
  list.each(shapes(mebibyte), fn(shape) {
    let #(name, text) = shape
    let budget = 16 * bit_array.byte_size(bit_array.from_string(text))
    let assert True =
      within_heap(fn() { json.parse(text, decode.dynamic) }, budget)
      as name
  })
}

/// Blueprint's exact-number parse, used for tool arguments, structured
/// output and buffered classification and transcription bodies, stays
/// within 32 heap words per input byte.
pub fn exact_json_parsing_stays_within_32_words_per_byte_test() {
  list.each(shapes(mebibyte), fn(shape) {
    let #(name, text) = shape
    let bytes = bit_array.byte_size(bit_array.from_string(text))
    let limits = value.default_limits() |> value.with_max_bytes(bytes)
    let assert True =
      within_heap(fn() { value.parse(text, limits) }, 32 * bytes)
      as name
  })
}

/// A custom reducer's own state is the adapter author's, but what reaches
/// it is bounded: an event over EventBytes fails the call before any step,
/// even when each of its lines is within LineBytes.
pub fn custom_reducer_never_receives_an_event_over_its_bound_test() {
  let assert Ok(server) = fake_server.start()
  let line = "data: " <> string.repeat("x", 600) <> "\n"
  process.spawn_unlinked(fn() {
    let assert Ok(socket) = fake_server.accept_connection(server, 5000)
    let assert Ok(_) = fake_server.read_request_headers(socket, 5000)
    let _ =
      fake_server.send_sse_stream(
        socket,
        [#(0, bit_array.from_string(line <> line <> "\n"))],
        True,
      )
    Nil
  })
  let config =
    provider.new(
      message.Custom("bounded-input"),
      "http://127.0.0.1:" <> int.to_string(server.port),
      fn(_request, _tools, _format) { Ok(provider.encoded("/events", "{}")) },
      fn() {
        provider.reducer(
          Nil,
          fn(_, _) { panic as "the reducer received an oversized event" },
          fn(_) { None },
        )
      },
    )
    |> provider.config
    |> llm_wire.with_limit(limit.LineBytes, 1024)
    |> llm_wire.with_limit(limit.EventBytes, 1024)
  let assert Ok(prepared) =
    llm_wire.prepare(config, llm_wire.request("m", [llm_wire.user("hi")]))
  use http <- http_test_helpers.with_client
  let assert Error(failure) = llm_wire.run(http, prepared)
  let assert error.LimitExceeded(limit.EventBytes, 1024, _) = failure.error
  fake_server.stop(server)
}
