import gleam/erlang/process
import gleam/int
import google_part_encoding_bench
import llm_wire/internal/google
import llm_wire/internal/limits
import llm_wire/message

/// One event may carry function-call arguments with a very large array. The
/// reducer runs inside the call's owner, which cannot serve its timers or a
/// close while it works, so reading the event must stay proportional to its
/// size. 80,000 small integers fit the default event limit and take
/// milliseconds when the work is linear. Decimals cost more: see the next test.
pub fn google_large_argument_array_is_read_in_bounded_time_test() {
  let done = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      let reducer = google.new(limits.default())
      process.send(
        done,
        google.step(reducer, google_part_encoding_bench.event("1", 80_000)).next,
      )
    })
  let read = process.receive(done, 2000)
  process.kill(worker)
  let assert Ok(Ok(#(_, [message.ToolArgumentsDelta(call_id: "call_1", ..)]))) =
    read
}

@external(erlang, "llm_wire_measure_ffi", "reductions")
fn reductions(run: fn() -> a) -> Int

/// A decimal costs between four and five times the work of a small integer,
/// nearly all of it where JSON Blueprint writes the number as text again. The
/// work is counted in reductions, which do not depend on the machine or its load:
/// about 200 for each of these decimals with Blueprint 5.0.0. The limit is about
/// five times that. Work that grows with the square of the size exceeds it many times.
pub fn google_large_decimal_array_costs_bounded_work_for_each_number_test() -> Nil {
  let reducer = google.new(limits.default())
  let event = google_part_encoding_bench.event("-46.633308", 80_000)
  let work =
    reductions(fn() {
      let assert Ok(#(_, [message.ToolArgumentsDelta(call_id: "call_1", ..)])) =
        google.step(reducer, event).next
    })
  assert work < 80_000 * 1000 as int.to_string(work)
}
