import gleam/bit_array
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import llm_wire/error
import llm_wire/internal/limits
import llm_wire/internal/sse
import llm_wire/limit

pub fn byte_by_byte_split_test() {
  let framer = sse.new(limits.default())
  let raw = "event: message\ndata: {\"text\": \"hello 🚀 world\"}\n\n"
  let bytes = bit_array.from_string(raw)
  let byte_list = split_bytes(bytes)

  let final_events =
    list.fold(byte_list, #(framer, []), fn(acc, single_byte) {
      let #(current_framer, collected) = acc
      let assert Ok(#(next_framer, new_events)) =
        sse.feed(current_framer, single_byte)
      #(next_framer, list.append(collected, new_events))
    })

  final_events.1
  |> should.equal([
    sse.ServerSentEvent(
      event: Some("message"),
      data: "{\"text\": \"hello 🚀 world\"}",
    ),
  ])
}

pub fn representative_frames_survive_every_single_byte_boundary_test() {
  let cases = [
    #(
      "event: response.output_text.delta\ndata: {\"delta\":\"left 🚀 right\"}\n\n",
      [
        sse.ServerSentEvent(
          event: Some("response.output_text.delta"),
          data: "{\"delta\":\"left 🚀 right\"}",
        ),
      ],
    ),
    #(
      ": keepalive\r\nevent: usage\r\ndata: first\r\ndata: second\r\nid: m-1\r\nretry: 3000\r\n\r\n",
      [
        sse.ServerSentEvent(event: Some("usage"), data: "first\nsecond"),
      ],
    ),
  ]
  list.each(cases, fn(example) {
    let #(raw, expected) = example
    let bits = bit_array.from_string(raw)
    list.each(split_boundaries(bits), fn(boundary) {
      let #(before, after) = boundary
      let framer = sse.new(limits.default())
      let assert Ok(#(framer, left_events)) = sse.feed(framer, before)
      let assert Ok(#(_framer, right_events)) = sse.feed(framer, after)
      list.append(left_events, right_events) |> should.equal(expected)
    })
  })
}

pub fn chunk_limit_test() {
  let framer = sse.new(limits.set(limits.default(), limit.ChunkBytes, 10))
  let chunk = <<"data: this is longer than ten bytes\n\n":utf8>>
  sse.feed(framer, chunk)
  |> should.be_error
}

pub fn line_limit_test() {
  let framer = sse.new(limits.set(limits.default(), limit.LineBytes, 15))
  let chunk = <<
    "data: this_is_a_very_long_line_exceeding_fifteen_bytes\n\n":utf8,
  >>
  sse.feed(framer, chunk)
  |> should.be_error
}

pub fn incomplete_eof_test() {
  let framer = sse.new(limits.default())
  let chunk = <<"data: incomplete":utf8>>
  let assert Ok(#(framer2, [])) = sse.feed(framer, chunk)
  sse.finish(framer2)
  |> should.be_error
}

pub fn finish_uncommitted_event_test() {
  let framer = sse.new(limits.default())
  let chunk = <<"data: final line\n":utf8>>
  let assert Ok(#(framer2, [])) = sse.feed(framer, chunk)
  let assert Ok(events) = sse.finish(framer2)
  events
  |> should.equal([
    sse.ServerSentEvent(event: None, data: "final line"),
  ])
}

fn split_bytes(bits: BitArray) -> List(BitArray) {
  case bits {
    <<b:size(8), rest:bits>> -> [<<b:size(8)>>, ..split_bytes(rest)]
    _ -> []
  }
}

fn split_boundaries(bits: BitArray) -> List(#(BitArray, BitArray)) {
  case bits {
    <<byte:size(8), rest:bits>> -> [
      #(<<>>, bits),
      ..list.map(split_boundaries(rest), fn(split) {
        let #(prefix, suffix) = split
        #(bit_array.append(<<byte:size(8)>>, prefix), suffix)
      })
    ]
    _ -> [#(<<>>, bits)]
  }
}

@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: atom.Atom) -> Int

fn feed_in_chunks(
  framer: sse.Framer,
  bits: BitArray,
  size: Int,
  acc: List(sse.ServerSentEvent),
) -> List(sse.ServerSentEvent) {
  case bit_array.byte_size(bits) <= size {
    True -> {
      let assert Ok(#(_framer, events)) = sse.feed(framer, bits)
      list.append(acc, events)
    }
    False -> {
      let assert Ok(head) = bit_array.slice(bits, 0, size)
      let assert Ok(tail) =
        bit_array.slice(bits, size, bit_array.byte_size(bits) - size)
      let assert Ok(#(framer, events)) = sse.feed(framer, head)
      feed_in_chunks(framer, tail, size, list.append(acc, events))
    }
  }
}

// A line under the default 1 MiB limit arriving in TCP-segment-sized chunks is
// scanned once, not once per chunk. The quadratic scan took about 4 s here;
// the linear one takes tens of milliseconds.
pub fn long_line_in_small_chunks_is_scanned_in_linear_time_test() {
  let payload = string.repeat("x", 1_040_000)
  let stream = bit_array.from_string("data: " <> payload <> "\r\n\r\n")
  let millisecond = atom.create("millisecond")
  let started = monotonic_time(millisecond)
  let events = feed_in_chunks(sse.new(limits.default()), stream, 1400, [])
  let elapsed = monotonic_time(millisecond) - started
  events
  |> should.equal([
    sse.ServerSentEvent(event: None, data: payload),
  ])
  { elapsed < 1000 } |> should.be_true
}

@external(erlang, "llm_wire_measure_ffi", "reductions")
fn reductions(run: fn() -> a) -> Int

fn long_line_work(bytes: Int) -> Int {
  let chunk = bit_array.from_string(string.repeat("x", 100))
  let limits =
    limits.default()
    |> limits.set(limit.LineBytes, 4_194_304)
    |> limits.set(limit.EventBytes, 4_194_304)
  let assert Ok(#(framer, [])) = sse.feed(sse.new(limits), <<"data: ":utf8>>)
  let chunks = list.repeat(chunk, bytes / 100)
  use <- reductions
  let framer =
    list.fold(chunks, framer, fn(framer, chunk) {
      let assert Ok(#(framer, [])) = sse.feed(framer, chunk)
      framer
    })
  let assert Ok(#(_, [event])) = sse.feed(framer, <<"\n\n":utf8>>)
  assert string.code_unit_size(event.data) == bytes
}

// Four times the bytes cost about four times the work. Copying or scanning
// the line so far once for each chunk costs up to sixteen times.
pub fn a_long_line_costs_work_linear_in_its_size_test() {
  let small = long_line_work(500_000)
  let large = long_line_work(2_000_000)
  assert large * 2 < small * 11
    as { int.to_string(small) <> " then " <> int.to_string(large) }
}

pub fn an_empty_chunk_after_a_split_carriage_return_changes_nothing_test() {
  let framer = sse.new(limits.default())
  let assert Ok(#(framer, [])) = sse.feed(framer, <<"data: one\r":utf8>>)
  let assert Ok(#(framer, [])) = sse.feed(framer, <<>>)
  let assert Ok(#(framer, [])) = sse.feed(framer, <<"data: two":utf8>>)
  let assert Ok(#(_, [event])) = sse.feed(framer, <<"\r\r\n":utf8>>)
  event.data |> should.equal("one\ntwo")
}

pub fn feed_partial_keeps_events_before_invalid_utf8_test() {
  let framer = sse.new(limits.default())
  let #(events, result) =
    sse.feed_partial(framer, <<"data: one\n\ndata: ":utf8, 0xff, "\n\n":utf8>>)
  events
  |> should.equal([
    sse.ServerSentEvent(event: None, data: "one"),
  ])
  result |> should.equal(Error(error.Protocol("Invalid UTF-8 in SSE stream")))
}

pub fn feed_partial_keeps_events_before_an_over_long_tail_test() {
  let framer = sse.new(limits.set(limits.default(), limit.LineBytes, 16))
  let #(events, result) =
    sse.feed_partial(framer, <<
      "data: one\n\n":utf8,
      string.repeat("x", 32):utf8,
    >>)
  list.length(events) |> should.equal(1)
  let assert Error(error.LimitExceeded(limit.LineBytes, 16, _)) = result
}

pub fn feed_partial_keeps_events_up_to_the_event_count_bound_test() {
  let framer = sse.new(limits.set(limits.default(), limit.QueueCount, 1))
  let #(events, result) =
    sse.feed_partial(framer, <<"data: one\n\ndata: two\n\n":utf8>>)
  list.length(events) |> should.equal(1)
  result |> should.equal(Error(error.LimitExceeded(limit.QueueCount, 1, 2)))
}

/// `id` and `retry` serve a client that reconnects; this one never does.
pub fn a_frame_with_only_an_id_is_no_event_test() {
  let assert Ok(#(_, events)) =
    sse.new(limits.default()) |> sse.feed(<<"id: 7\nretry: 3000\n\n">>)
  assert events == []
}
