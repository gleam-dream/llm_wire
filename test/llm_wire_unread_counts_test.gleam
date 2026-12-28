//// The counts are a running total, not an item in a line: the next read gets
//// the newest, and they need no room in the queue.

import gleam/list
import gleam/option.{None, Some}
import llm_wire/error
import llm_wire/internal/adapter
import llm_wire/internal/builtin
import llm_wire/internal/config
import llm_wire/internal/limits
import llm_wire/internal/owner
import llm_wire/internal/stream_types
import llm_wire/limit
import llm_wire/message
import llm_wire/provider
import owner_provider_helper

fn usage(output: Int) -> message.Usage {
  message.Usage(10, output, 10 + output, None, None, None)
}

fn counts(output: Int) -> message.Progress {
  message.UsageUpdate(usage(output))
}

fn text(text: String) -> message.Progress {
  message.TextDelta("b", text)
}

/// Starts an owner nobody reads from and feeds it one event for each step.
fn unread(
  steps: List(adapter.Step(Int)),
  bounds: List(#(limit.Limit, Int)),
) -> owner.Stream {
  let adapter =
    provider.new(
      message.Custom("scripted"),
      "https://provider.invalid",
      fn(_, _, _) { Ok(provider.encoded("/events", "{}")) },
      fn() {
        adapter.reducer(0, fn(seen, _) {
          let assert [step, ..] = list.drop(steps, seen)
          case step.next {
            adapter.Continue(_) ->
              adapter.Step(..step, next: adapter.Continue(seen + 1))
            _ -> step
          }
        })
      },
    )
  let stream = start(adapter, bounds)
  list.each(steps, fn(_) {
    owner.feed_chunk(stream, <<"event: a\ndata: x\n\n":utf8>>)
  })
  stream
}

fn start(
  adapter: adapter.Adapter,
  bounds: List(#(limit.Limit, Int)),
) -> owner.Stream {
  let limits =
    list.fold(bounds, limits.default(), fn(all, bound) {
      limits.set(all, bound.0, bound.1)
    })
  let assert Ok(stream) =
    owner_provider_helper.start(
      adapter,
      limits,
      config.default_timeouts(),
      owner.TransportPort(fn() { Nil }, fn() { Nil }, fn() { Nil }),
      [],
    )
  stream
}

fn read(stream: owner.Stream) -> message.Progress {
  let assert Ok(stream_types.NextProgress(progress)) =
    owner.next(stream, Some(1000))
  progress
}

fn ending(
  stream: owner.Stream,
) -> #(stream_types.TerminalOutcome, stream_types.Observed) {
  let assert Ok(stream_types.StreamTerminal(outcome, observed)) =
    owner.next(stream, Some(1000))
  #(outcome, observed)
}

/// One read before closing is enough to learn what the call has cost so far.
pub fn a_caller_who_reads_once_and_closes_has_the_newest_counts_test() {
  let stream =
    unread(
      [
        provider.continue(0, [counts(1)]),
        provider.continue(0, [text("a")]),
        provider.continue(0, [counts(50)]),
      ],
      [#(limit.QueueCount, 2)],
    )
  assert read(stream) == counts(50)
  assert owner.close(stream) == stream_types.ConsumerClosed
}

/// `close` itself answers no counts, so what nobody read stays unknown.
pub fn closing_without_a_read_answers_only_closed_test() {
  let stream = unread([provider.continue(0, [counts(1)])], [])
  assert owner.close(stream) == stream_types.ConsumerClosed
}

/// Each update replaces the one before, so an unread one is not shown twice.
pub fn unread_counts_are_handed_over_once_test() {
  let stream =
    unread(
      [
        provider.continue(0, [counts(1), counts(2)]),
        provider.continue(0, [text("a")]),
        provider.end(provider.text("a"), None, []),
      ],
      [],
    )
  assert read(stream) == counts(2)
  assert read(stream) == text("a")
  let #(outcome, observed) = ending(stream)
  assert outcome == stream_types.StreamFinished(stream_types.CompletedText("a"))
  assert observed.usage == Some(usage(2))
}

/// A report with a negative count is ignored, and the one before it stands.
pub fn a_negative_report_reaches_no_reader_test() {
  let stream =
    unread(
      [
        provider.continue(0, [counts(1)]),
        provider.continue(0, [counts(-1)]),
        provider.end(provider.text("a"), None, []),
      ],
      [],
    )
  assert read(stream) == counts(1)
  let #(_, observed) = ending(stream)
  assert observed.usage == Some(usage(1))
}

/// "a" takes 34 bytes, so not one byte is left when the counts arrive.
pub fn a_queue_full_by_bytes_has_nothing_to_do_with_counts_test() {
  let stream =
    unread(
      [
        provider.continue(0, [text("a")]),
        provider.end(provider.text("a"), None, [counts(7)]),
      ],
      [#(limit.QueueBytes, 34)],
    )
  assert read(stream) == counts(7)
  assert read(stream) == text("a")
  let #(outcome, observed) = ending(stream)
  assert outcome == stream_types.StreamFinished(stream_types.CompletedText("a"))
  assert observed.usage == Some(usage(7))
}

/// Counts take no place, so output still has all of the queue.
pub fn counts_take_no_place_from_output_test() {
  let stream =
    unread(
      [
        provider.continue(0, [counts(1)]),
        provider.end(provider.text("a"), None, [text("a")]),
      ],
      [#(limit.QueueCount, 1)],
    )
  assert read(stream) == counts(1)
  assert read(stream) == text("a")
  let #(outcome, _) = ending(stream)
  assert outcome == stream_types.StreamFinished(stream_types.CompletedText("a"))
}

/// Gemini sends text and counts in one event.
pub fn google_counts_beside_text_need_no_place_test() {
  let stream =
    start(builtin.google_adapter(fn() { "k" }, None), [
      #(limit.QueueCount, 1),
    ])
  owner.feed_chunk(stream, <<
    "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Hi\"}]}}],\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":3,\"totalTokenCount\":13}}\n\n":utf8,
  >>)
  assert read(stream) == counts(3)
  let assert message.TextDelta(_, "Hi") = read(stream)
  assert owner.close(stream) == stream_types.ConsumerClosed
}

/// The provider's error says more than a queue that its last text overfilled.
pub fn a_rejection_whose_progress_did_not_fit_keeps_its_error_test() {
  let stream =
    unread(
      [
        provider.continue(0, [text("a")]),
        provider.reject("boom", [text("b"), counts(5)]),
      ],
      [#(limit.QueueCount, 1)],
    )
  assert read(stream) == counts(5)
  assert read(stream) == text("a")
  let #(outcome, observed) = ending(stream)
  assert outcome
    == stream_types.StreamFailed(
      error.Protocol("boom"),
      stream_types.MayHaveReachedProvider,
    )
  assert observed.usage == Some(usage(5))
}

/// Every way a reply can succeed still knows that a hosted tool started.
pub fn a_hosted_tool_is_known_after_every_ending_test() {
  let call = message.tool_call("c", "calc", "{}")
  use terminal <- list.each([
    provider.text("a"),
    provider.refused("no"),
    provider.output_limited("a", [call]),
    provider.unrecognized_stop("new", "a", []),
    provider.failed(Some("boom"), "x"),
  ])
  let stream =
    unread(
      [
        provider.continue(0, []) |> adapter.hosted_tool_started,
        provider.end(terminal, None, []),
      ],
      [],
    )
  let #(_, observed) = ending(stream)
  assert observed.hosted_tool
}

/// The call has ended, and its end was reported. A head that arrives later
/// does not change it.
pub fn a_late_response_head_does_not_change_the_ending_test() {
  let stream = unread([], [])
  let failure = error.DeadlineExceeded(error.WholeCall)
  owner.feed_failure(stream, failure, stream_types.MayHaveReachedProvider)
  owner.request_was_sent(stream, Some(stream_types.ErrorReply(429, None, <<>>)))
  let #(outcome, _) = ending(stream)
  assert outcome
    == stream_types.StreamFailed(failure, stream_types.MayHaveReachedProvider)
}
