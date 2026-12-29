//// The per-call owner process. It frames SSE, steps the reducer, bounds
//// every queue and text, runs the call's three timers and delivers progress
//// to exactly one reader at a time. It monitors its creator and is not
//// linked to it: creator death releases the HTTP stream, and an owner exit
//// reaches a reader as a typed read error, never as an exit signal.

import gleam/bit_array
import gleam/erlang/process
import gleam/erlang/reference
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import llm_wire/error
import llm_wire/internal/adapter
import llm_wire/internal/call_admission
import llm_wire/internal/config.{type Timeouts}
import llm_wire/internal/limits.{type Limits}
import llm_wire/internal/observe
import llm_wire/internal/sse
import llm_wire/internal/stream_types.{
  type Delivery, type ReadError, type ReadResult, type TerminalOutcome,
}
import llm_wire/internal/tool_def
import llm_wire/limit
import llm_wire/message
import llm_wire/telemetry
import llm_wire/tool

pub opaque type Stream {
  Stream(subject: process.Subject(Message))
}

/// `read_to_end` asks the worker to read the rest of the body within the
/// trailing-read bound and report `body_released` once its HTTP scope has
/// exited; `close` cancels the request.
pub type TransportPort {
  TransportPort(
    request_more: fn() -> Nil,
    read_to_end: fn() -> Nil,
    close: fn() -> Nil,
  )
}

/// The trailing-read bound (ADR 0019): after a provider terminal the worker
/// reads the rest of the body for at most this long, one deadline set when
/// it starts ...
pub const trailing_read_ms = 1000

/// ... and at most this many bytes.
pub const trailing_read_bytes = 65_536

/// Longest the owner waits for the worker after asking it to read to the
/// end: the worker's own bound plus a margin.
fn read_to_end_backstop_ms() -> Int {
  trailing_read_ms + 1000
}

/// Everything one execution's owner needs.
pub type Setup {
  Setup(
    context: observe.Context,
    reducer: adapter.Reducer,
    limits: Limits,
    timeouts: Timeouts,
    tools: List(tool_def.Tool),
    checks: tool.ToolCallChecks,
  )
}

type Message {
  Next(
    read_id: reference.Reference,
    reply_to: process.Subject(Result(ReadResult, ReadError)),
    consumer_pid: process.Pid,
  )
  Close(reply_to: process.Subject(stream_types.CloseOutcome))
  CancelPendingRead(
    read_id: reference.Reference,
    reply_to: process.Subject(CancelPendingReadResult),
  )
  FeedChunk(chunk: BitArray)
  FeedEof
  BodyReleased
  ReadToEndBackstop
  FeedFailure(error.Error, Delivery)
  /// The next part of the body of an error reply.
  FeedErrorBody(BitArray)
  /// The body of an error reply ended, so the reply is complete.
  ErrorReplyEnded
  /// The response head arrived. `error_reply` is set for an error status.
  RequestWasSent(error_reply: Option(stream_types.ErrorReply))
  TimerFired(timeout: error.Timeout)
  DownMessage(process.Down)
}

type State {
  State(
    self_subject: process.Subject(Message),
    context: observe.Context,
    limits: Limits,
    timeouts: Timeouts,
    framer: sse.Framer,
    reducer: adapter.Reducer,
    admitted_tools: List(tool_def.Tool),
    tool_call_checks: tool.ToolCallChecks,
    queue: List(message.Progress),
    queue_count: Int,
    queue_bytes: Int,
    pending_read: Option(PendingRead),
    transport: TransportPort,
    transport_closed: Bool,
    whole_call_timer: Option(process.Timer),
    first_token_timer: Option(process.Timer),
    idle_timer: Option(process.Timer),
    ending: Ending,
    response_bytes_received: Int,
    progress_text_bytes: Int,
    progress_blocks: List(#(String, Int)),
    outstanding_read_credit: Bool,
    observed: stream_types.Observed,
    /// An error status whose body is still being read.
    error_reply: Option(stream_types.ErrorReply),
    /// No read has been given the counts in `observed` yet. They replace each
    /// other, so they wait here and never in the queue. A waiting reader gets
    /// them at once, so while one waits this is `False`.
    counts_unread: Bool,
    consumer_monitor: process.Monitor,
  )
}

/// Where the stream is in ending. The outcome is latched once, and
/// delivered only from `Ended`.
type Ending {
  Open
  /// The provider terminal latched `outcome`; the worker is reading the rest
  /// of the body, and `backstop` bounds the wait for it.
  ReadingToEnd(outcome: TerminalOutcome, backstop: process.Timer)
  Ended(outcome: TerminalOutcome)
}

type PendingRead {
  PendingRead(
    read_id: reference.Reference,
    caller: process.Subject(Result(ReadResult, ReadError)),
    consumer_pid: process.Pid,
    monitor: process.Monitor,
  )
}

type CancelPendingReadResult {
  CancelWon
  DeliveryWon
}

pub fn owner_pid(stream: Stream) -> Result(process.Pid, Nil) {
  process.subject_owner(stream.subject)
}

/// Starts the owner. `whole_call_ms` is the time left in the call's budget.
/// The transport starts inside
/// the owner, so its linked worker shares the owner's lifetime.
pub fn start(
  setup: Setup,
  whole_call_ms: Int,
  start_transport: fn(Stream) -> TransportPort,
) -> Result(Stream, Nil) {
  let consumer_pid = process.self()
  let builder =
    actor.new_with_initialiser(5000, fn(subject) {
      // The owner's lifetime follows its creator through this monitor alone.
      // `actor.start` links the two, and a link would also end the creator
      // whenever the owner exits abnormally or is killed by `close`; the
      // creator learns of an owner exit from its own monitor in `next` and
      // `close`. Monitor first, so no creator exit goes unseen.
      let consumer_monitor = process.monitor(consumer_pid)
      process.unlink(consumer_pid)
      let transport = start_transport(Stream(subject))
      let whole_call_timer =
        Some(process.send_after(
          subject,
          whole_call_ms,
          TimerFired(error.WholeCall),
        ))
      let first_token_timer =
        option.map(setup.timeouts.first_token, fn(ms) {
          process.send_after(subject, ms, TimerFired(error.FirstToken))
        })
      let selector =
        process.new_selector()
        |> process.select(subject)
        |> process.select_monitors(DownMessage)
      let initial_state =
        State(
          self_subject: subject,
          context: setup.context,
          limits: setup.limits,
          timeouts: setup.timeouts,
          framer: sse.new(setup.limits),
          reducer: setup.reducer,
          admitted_tools: setup.tools,
          tool_call_checks: setup.checks,
          queue: [],
          queue_count: 0,
          queue_bytes: 0,
          pending_read: None,
          transport: transport,
          transport_closed: False,
          whole_call_timer:,
          first_token_timer:,
          idle_timer: None,
          ending: Open,
          response_bytes_received: 0,
          progress_text_bytes: 0,
          progress_blocks: [],
          outstanding_read_credit: True,
          observed: stream_types.nothing_observed,
          error_reply: None,
          counts_unread: False,
          consumer_monitor: consumer_monitor,
        )
      transport.request_more()
      actor.initialised(initial_state)
      |> actor.selecting(selector)
      |> actor.returning(subject)
      |> Ok
    })
    |> actor.on_message(handle_message)
  case actor.start(builder) {
    Ok(started) -> Ok(Stream(started.data))
    Error(_) -> Error(Nil)
  }
}

type ReadWait {
  Delivered(Result(ReadResult, ReadError))
  OwnerStopped
}

type CancelWait {
  CancelAcknowledged(CancelPendingReadResult)
  OwnerFinished
}

/// Waits for the next item. `None` waits until one arrives: the owner's
/// timers bound that wait. `Some(ms)` gives up after `ms` with
/// `ReadTimeout` and keeps the stream readable.
pub fn next(
  stream: Stream,
  timeout_ms: Option(Int),
) -> Result(ReadResult, ReadError) {
  case owner_pid(stream) {
    Error(Nil) -> Error(stream_types.StreamClosed)
    Ok(pid) ->
      case process.is_alive(pid) {
        False -> Error(stream_types.StreamClosed)
        True -> {
          let monitor = process.monitor(pid)
          let reply_to = process.new_subject()
          let read_id = reference.new()
          process.send(stream.subject, Next(read_id, reply_to, process.self()))
          let selector =
            process.new_selector()
            |> process.select_map(reply_to, Delivered)
            |> process.select_specific_monitor(monitor, fn(_) { OwnerStopped })
          let received = case timeout_ms {
            None -> Ok(process.selector_receive_forever(selector))
            Some(ms) -> process.selector_receive(selector, ms)
          }
          let result = case received {
            Ok(Delivered(result)) -> result
            Ok(OwnerStopped) -> delivered_before_exit(reply_to)
            Error(Nil) -> {
              let cancelled = process.new_subject()
              process.send(
                stream.subject,
                CancelPendingRead(read_id, cancelled),
              )
              // Await the acknowledgement to avoid leaving a late reply in the
              // caller mailbox. A terminal owner may exit instead of replying
              // to this cancellation; its previously sent result wins.
              case
                process.new_selector()
                |> process.select_map(cancelled, CancelAcknowledged)
                |> process.select_specific_monitor(monitor, fn(_) {
                  OwnerFinished
                })
                |> process.selector_receive(5000)
              {
                Ok(CancelAcknowledged(CancelWon)) ->
                  Error(stream_types.ReadTimeout)
                Ok(CancelAcknowledged(DeliveryWon)) | Ok(OwnerFinished) ->
                  delivered_before_exit(reply_to)
                Error(Nil) -> Error(stream_types.OwnerUnavailable)
              }
            }
          }
          process.demonitor_process(monitor)
          result
        }
      }
  }
}

fn delivered_before_exit(
  reply: process.Subject(Result(ReadResult, ReadError)),
) -> Result(ReadResult, ReadError) {
  case process.receive(reply, 0) {
    Ok(value) -> value
    Error(Nil) -> Error(stream_types.OwnerUnavailable)
  }
}

/// Ends the call. Idempotent; an owner that does not answer within 5 s is
/// killed, which also ends its transport worker. The kill reaches no other
/// process: the owner is linked to its worker only.
pub fn close(stream: Stream) -> stream_types.CloseOutcome {
  case owner_pid(stream) {
    Error(Nil) -> stream_types.AlreadyTerminal
    Ok(pid) -> {
      let monitor = process.monitor(pid)
      let reply_to = process.new_subject()
      process.send(stream.subject, Close(reply_to: reply_to))
      let outcome = case
        process.new_selector()
        |> process.select_map(reply_to, Some)
        |> process.select_specific_monitor(monitor, fn(_) { None })
        |> process.selector_receive(5000)
      {
        Ok(Some(outcome)) -> outcome
        Ok(None) ->
          process.receive(reply_to, 0)
          |> result.unwrap(stream_types.AlreadyTerminal)
        Error(Nil) -> {
          process.kill(pid)
          stream_types.ConsumerClosed
        }
      }
      process.demonitor_process(monitor)
      outcome
    }
  }
}

pub fn feed_chunk(stream: Stream, chunk: BitArray) -> Nil {
  process.send(stream.subject, FeedChunk(chunk))
}

pub fn feed_eof(stream: Stream) -> Nil {
  process.send(stream.subject, FeedEof)
}

/// The worker has read to the end, or cut the body, and left its HTTP scope.
pub fn body_released(stream: Stream) -> Nil {
  process.send(stream.subject, BodyReleased)
}

pub fn feed_failure(
  stream: Stream,
  failure: error.Error,
  delivery: Delivery,
) -> Nil {
  process.send(stream.subject, FeedFailure(failure, delivery))
}

pub fn feed_error_body(stream: Stream, bytes: BitArray) -> Nil {
  process.send(stream.subject, FeedErrorBody(bytes))
}

pub fn error_reply_ended(stream: Stream) -> Nil {
  process.send(stream.subject, ErrorReplyEnded)
}

pub fn request_was_sent(
  stream: Stream,
  error_reply: Option(stream_types.ErrorReply),
) -> Nil {
  process.send(stream.subject, RequestWasSent(error_reply:))
}

fn handle_message(state: State, msg: Message) -> actor.Next(State, Message) {
  case msg {
    Next(read_id, reply_to, caller_pid) ->
      handle_next(state, read_id, reply_to, caller_pid)
    Close(reply_to) -> handle_close(state, reply_to)
    CancelPendingRead(read_id, reply_to) ->
      case state.pending_read {
        Some(pending) if pending.read_id == read_id -> {
          process.demonitor_process(pending.monitor)
          process.send(reply_to, CancelWon)
          actor.continue(State(..state, pending_read: None))
        }
        _ -> {
          process.send(reply_to, DeliveryWon)
          actor.continue(state)
        }
      }
    FeedChunk(chunk) -> handle_chunk(state, chunk)
    FeedEof -> handle_eof(state)
    BodyReleased | ReadToEndBackstop -> end_reading(state)
    FeedFailure(failure, delivery) ->
      case state.ending {
        ReadingToEnd(..) | Ended(_) -> actor.continue(state)
        Open -> {
          let cleaned = perform_cleanup(state)
          finish(cleaned, stream_types.StreamFailed(failure, delivery))
        }
      }
    FeedErrorBody(bytes) ->
      case state.ending, state.error_reply {
        Open, Some(reply) -> {
          let error_reply =
            Some(
              stream_types.ErrorReply(..reply, body: <<
                reply.body:bits,
                bytes:bits,
              >>),
            )
          actor.continue(State(..state, error_reply:))
        }
        _, _ -> actor.continue(state)
      }
    ErrorReplyEnded ->
      case state.ending, state.error_reply {
        Open, Some(reply) -> {
          let stream_types.Broken(error:, delivery:) =
            stream_types.error_status(reply, error.WholeBody)
          // The reply is whole, so it is no longer one that can be cut.
          finish(
            perform_cleanup(State(..state, error_reply: None)),
            stream_types.StreamFailed(error, delivery),
          )
        }
        _, _ -> actor.continue(state)
      }
    RequestWasSent(error_reply:) -> {
      observe.emit(
        state.context,
        telemetry.RequestSent,
        telemetry.ResponseStarted,
      )
      actor.continue(State(..state, error_reply:))
    }
    TimerFired(timeout) -> handle_timer(state, timeout)
    DownMessage(down) -> handle_down(state, down)
  }
}

fn handle_next(
  state: State,
  read_id: reference.Reference,
  reply_to: process.Subject(Result(ReadResult, ReadError)),
  caller_pid: process.Pid,
) -> actor.Next(State, Message) {
  let state = case state.pending_read {
    Some(pending) if pending.consumer_pid == caller_pid -> {
      process.demonitor_process(pending.monitor)
      State(..state, pending_read: None)
    }
    _ -> state
  }
  case state.pending_read {
    Some(_) -> {
      process.send(reply_to, Error(stream_types.ConcurrentReadConflict))
      actor.continue(state)
    }
    None ->
      case unread_counts(state), state.queue {
        Some(usage), _ -> {
          let counts = stream_types.NextProgress(message.UsageUpdate(usage))
          process.send(reply_to, Ok(counts))
          if_needed_request_bytes(State(..state, counts_unread: False))
        }
        None, [head, ..tail] -> {
          process.send(reply_to, Ok(stream_types.NextProgress(head)))
          let updated =
            State(
              ..state,
              queue: tail,
              queue_count: state.queue_count - 1,
              queue_bytes: state.queue_bytes - size_of_progress(head),
            )
          if_needed_request_bytes(updated)
        }
        None, [] ->
          case state.ending {
            Ended(terminal) -> {
              process.send(reply_to, Ok(terminal_result(state, terminal)))
              let _ = perform_cleanup(state)
              actor.stop()
            }
            Open | ReadingToEnd(..) -> {
              let monitor = process.monitor(caller_pid)
              let pending = PendingRead(read_id, reply_to, caller_pid, monitor)
              if_needed_request_bytes(
                State(..state, pending_read: Some(pending)),
              )
            }
          }
      }
  }
}

fn unread_counts(state: State) -> Option(message.Usage) {
  case state.counts_unread {
    True -> state.observed.usage
    False -> None
  }
}

fn terminal_result(state: State, terminal: TerminalOutcome) -> ReadResult {
  stream_types.StreamTerminal(terminal, state.observed)
}

fn handle_close(
  state: State,
  reply_to: process.Subject(stream_types.CloseOutcome),
) -> actor.Next(State, Message) {
  case state.ending {
    Ended(_) -> {
      process.send(reply_to, stream_types.AlreadyTerminal)
      let _ = perform_cleanup(state)
      actor.stop()
    }
    ReadingToEnd(outcome, backstop) -> {
      // The latched outcome still reaches a reader already waiting; the
      // close is requested, not awaited, as for any close.
      process.cancel_timer(backstop)
      let cleaned = perform_cleanup(state)
      deliver_to_pending(cleaned, outcome)
      process.send(reply_to, stream_types.AlreadyTerminal)
      actor.stop()
    }
    Open -> {
      let cleaned = perform_cleanup(state)
      observe.emit(state.context, telemetry.Cancelled, telemetry.ConsumerClosed)
      let outcome = stream_types.StreamCancelledLocally
      case cleaned.pending_read {
        Some(pending) -> {
          process.demonitor_process(pending.monitor)
          process.send(pending.caller, Ok(terminal_result(cleaned, outcome)))
        }
        None -> Nil
      }
      process.send(reply_to, stream_types.ConsumerClosed)
      actor.stop()
    }
  }
}

fn handle_chunk(state: State, chunk: BitArray) -> actor.Next(State, Message) {
  case state.ending {
    ReadingToEnd(..) | Ended(_) -> actor.continue(state)
    Open -> {
      let received = state.response_bytes_received + bit_array.byte_size(chunk)
      let with_bytes =
        State(
          ..state,
          response_bytes_received: received,
          outstanding_read_credit: False,
        )
      case received > state.limits.response_body_bytes_limit {
        True ->
          fail_stream(
            with_bytes,
            error.LimitExceeded(
              limit.ResponseBodyBytes,
              state.limits.response_body_bytes_limit,
              received,
            ),
          )
        False ->
          // Events framed before a framing failure still count: a provider
          // terminal among them latches the outcome and the failure, in
          // bytes after it, is ignored.
          case sse.feed_partial(with_bytes.framer, chunk) {
            #(events, Error(problem)) ->
              process_sse_events(with_bytes, events, Error(problem))
            #(events, Ok(next_framer)) ->
              process_sse_events(
                State(..with_bytes, framer: next_framer),
                events,
                Ok(Nil),
              )
          }
      }
    }
  }
}

/// Steps the reducer through `events`, then applies `framing`: a failure in
/// the bytes after them ends the stream unless a provider terminal came
/// first.
fn process_sse_events(
  state: State,
  events: List(sse.ServerSentEvent),
  framing: Result(Nil, error.Error),
) -> actor.Next(State, Message) {
  case events {
    [] ->
      case framing {
        Ok(Nil) -> if_needed_request_bytes(state)
        Error(problem) -> fail_stream(state, problem)
      }
    [event, ..rest] -> {
      // Any provider event, a ping included, shows the stream is alive.
      let state = touch_idle_timer(state)
      let adapter.Step(progress:, hosted_tool:, next:) =
        state.reducer.step(event)
      // The facts come first: neither the step's result, the queue nor an
      // ending can lose them.
      let #(counts, output) = list.partition(progress, is_counts)
      let counts = list.filter(counts, is_usable)
      let state = record_facts(state, counts, hosted_tool)
      case next, ingest_output(state, output) {
        adapter.Rejected(problem), Ok(after)
        | adapter.Rejected(problem), Error(#(after, _))
        | _, Error(#(after, problem))
        -> fail_stream(after, problem)
        adapter.Continue(reducer), Ok(after) ->
          process_sse_events(State(..after, reducer:), rest, framing)
        adapter.Ended(terminal), Ok(after) ->
          read_to_end(after, case admit(after, terminal) {
            Ok(outcome) -> stream_types.StreamFinished(outcome)
            Error(problem) ->
              stream_types.StreamFailed(problem, stream_types.ResponseCompleted)
          })
      }
    }
  }
}

fn is_counts(progress: message.Progress) -> Bool {
  case progress {
    message.UsageUpdate(_) -> True
    _ -> False
  }
}

/// Checks the counts of every adapter: an update with a negative one is
/// ignored, and the update before it stands. The Anthropic and Google reducers
/// also check the parts that they add together, because a sum can hide one.
fn is_usable(counts: message.Progress) -> Bool {
  case counts {
    message.UsageUpdate(usage) -> !stream_types.has_negative_count(usage)
    _ -> True
  }
}

/// The one place where the facts of an event are recorded. A waiting reader
/// gets new counts at once; otherwise the next read does.
fn record_facts(
  state: State,
  counts: List(message.Progress),
  hosted_tool: Bool,
) -> State {
  let observed = stream_types.with_counts(state.observed, counts)
  let hosted_tool = observed.hosted_tool || hosted_tool
  let state =
    State(..state, observed: stream_types.Observed(..observed, hosted_tool:))
  case list.last(counts), state.pending_read {
    Error(Nil), _ -> state
    Ok(newest), Some(pending) -> deliver(state, pending, newest)
    Ok(_), None -> State(..state, counts_unread: True)
  }
}

fn deliver(
  state: State,
  pending: PendingRead,
  progress: message.Progress,
) -> State {
  process.demonitor_process(pending.monitor)
  process.send(pending.caller, Ok(stream_types.NextProgress(progress)))
  State(..state, pending_read: None)
}

fn ingest_output(
  state: State,
  output: List(message.Progress),
) -> Result(State, #(State, error.Error)) {
  list.try_fold(output, state, fn(current, progress) {
    use accepted <- result.map(
      accept_progress(current, progress)
      |> result.map_error(fn(problem) { #(current, problem) }),
    )
    case accepted.pending_read {
      Some(pending) -> deliver(accepted, pending, progress)
      None ->
        State(
          ..accepted,
          queue: list.append(accepted.queue, [progress]),
          queue_count: accepted.queue_count + 1,
          queue_bytes: accepted.queue_bytes + size_of_progress(progress),
        )
    }
  })
}

fn accept_progress(
  state: State,
  progress: message.Progress,
) -> Result(State, error.Error) {
  use validated <- result.try(validate_progress(state, progress))
  use Nil <- result.map(queue_room(validated, size_of_progress(progress)))
  case is_semantic_progress(progress) {
    True -> first_progress(validated)
    False -> validated
  }
}

fn queue_room(state: State, size: Int) -> Result(Nil, error.Error) {
  let count = state.queue_count + 1
  let bytes = state.queue_bytes + size
  let limits = state.limits
  case count > limits.queue_count_limit, bytes > limits.queue_bytes_limit {
    True, _ ->
      Error(error.LimitExceeded(
        limit.QueueCount,
        limits.queue_count_limit,
        count,
      ))
    _, True ->
      Error(error.LimitExceeded(
        limit.QueueBytes,
        limits.queue_bytes_limit,
        bytes,
      ))
    False, False -> Ok(Nil)
  }
}

/// The first progress event ends the first-token timer and starts the idle
/// gap.
fn first_progress(state: State) -> State {
  case state.observed.output_started {
    True -> state
    False -> {
      cancel(state.first_token_timer)
      observe.emit(state.context, telemetry.FirstProgress, telemetry.Received)
      touch_idle_timer(
        State(
          ..state,
          observed: stream_types.Observed(
            ..state.observed,
            output_started: True,
          ),
          first_token_timer: None,
        ),
      )
    }
  }
}

fn validate_progress(
  state: State,
  progress: message.Progress,
) -> Result(State, error.Error) {
  case progress {
    message.TextDelta(block_id, text) ->
      add_progress_text(state, "text:" <> block_id, text)
    message.RefusalDelta(block_id, text) ->
      add_progress_text(state, "refusal:" <> block_id, text)
    message.ReasoningDelta(block_id, text) ->
      add_progress_text(state, "reasoning:" <> block_id, text)
    // Reducers bound argument bytes per call and in total.
    message.ToolArgumentsDelta(..) -> Ok(state)
    message.UsageUpdate(_) -> Ok(state)
    message.UnrecognizedEvent(provider_name, name) -> {
      let bytes =
        bit_array.byte_size(bit_array.from_string(provider_name))
        + bit_array.byte_size(bit_array.from_string(name))
      case bytes > state.limits.extension_bytes_limit {
        True ->
          Error(error.LimitExceeded(
            limit.ExtensionBytes,
            state.limits.extension_bytes_limit,
            bytes,
          ))
        False -> Ok(state)
      }
    }
  }
}

fn add_progress_text(
  state: State,
  block_key: String,
  text: String,
) -> Result(State, error.Error) {
  let delta_bytes = bit_array.byte_size(bit_array.from_string(text))
  let prior = case list.key_find(state.progress_blocks, block_key) {
    Ok(bytes) -> bytes
    Error(Nil) -> 0
  }
  let block_bytes = prior + delta_bytes
  let total_bytes = state.progress_text_bytes + delta_bytes
  let blocks = list.key_set(state.progress_blocks, block_key, block_bytes)
  case
    block_bytes > state.limits.text_bytes_per_block_limit,
    total_bytes > state.limits.total_text_bytes_limit,
    list.length(blocks) > state.limits.active_blocks_limit
  {
    True, _, _ ->
      Error(error.LimitExceeded(
        limit.TextBytesPerBlock,
        state.limits.text_bytes_per_block_limit,
        block_bytes,
      ))
    _, True, _ ->
      Error(error.LimitExceeded(
        limit.TotalTextBytes,
        state.limits.total_text_bytes_limit,
        total_bytes,
      ))
    _, _, True ->
      Error(error.LimitExceeded(
        limit.ActiveBlocks,
        state.limits.active_blocks_limit,
        list.length(blocks),
      ))
    False, False, False ->
      Ok(
        State(
          ..state,
          progress_text_bytes: total_bytes,
          progress_blocks: blocks,
        ),
      )
  }
}

/// Records the terminal and delivers it when a reader waits and no progress
/// is queued ahead of it. The terminal has its own slot, outside the
/// bounded progress queue.
fn finish(
  state: State,
  terminal: TerminalOutcome,
) -> actor.Next(State, Message) {
  let terminal = case terminal {
    stream_types.StreamFailed(problem, delivery) -> {
      let stream_types.Broken(error:, delivery:) =
        stream_types.Broken(problem, delivery)
        |> stream_types.reported(state.error_reply)
      stream_types.StreamFailed(error, delivery)
    }
    stream_types.StreamFinished(_) | stream_types.StreamCancelledLocally ->
      terminal
  }
  observe_terminal(state, terminal)
  settle(state, terminal)
}

fn observe_terminal(state: State, terminal: TerminalOutcome) -> Nil {
  observe.emit(
    state.context,
    telemetry.Terminal,
    terminal_outcome_name(terminal),
  )
}

/// Makes the outcome deliverable and delivers it to a waiting reader.
fn settle(
  state: State,
  terminal: TerminalOutcome,
) -> actor.Next(State, Message) {
  let state = State(..state, ending: Ended(terminal))
  case state.pending_read {
    Some(_) if state.queue == [] -> {
      deliver_to_pending(state, terminal)
      let _ = perform_cleanup(state)
      actor.stop()
    }
    _ -> actor.continue(state)
  }
}

fn deliver_to_pending(state: State, terminal: TerminalOutcome) -> Nil {
  case state.pending_read {
    Some(pending) if state.queue == [] -> {
      process.demonitor_process(pending.monitor)
      process.send(pending.caller, Ok(terminal_result(state, terminal)))
    }
    _ -> Nil
  }
}

/// A provider terminal latched `terminal` before the end of the body: the
/// generation timers stop, the worker reads the rest of the body, and the
/// outcome waits for it (ADR 0019).
fn read_to_end(
  state: State,
  terminal: TerminalOutcome,
) -> actor.Next(State, Message) {
  cancel(state.whole_call_timer)
  cancel(state.first_token_timer)
  cancel(state.idle_timer)
  observe_terminal(state, terminal)
  let state =
    State(
      ..state,
      whole_call_timer: None,
      first_token_timer: None,
      idle_timer: None,
    )
  state.transport.read_to_end()
  let backstop =
    process.send_after(
      state.self_subject,
      read_to_end_backstop_ms(),
      ReadToEndBackstop,
    )
  actor.continue(State(..state, ending: ReadingToEnd(terminal, backstop)))
}

/// The worker left its HTTP scope, or the backstop passed first and the
/// body is closed now. Either way the latched outcome stands.
fn end_reading(state: State) -> actor.Next(State, Message) {
  case state.ending {
    ReadingToEnd(terminal, backstop) -> {
      process.cancel_timer(backstop)
      settle(perform_cleanup(state), terminal)
    }
    Open | Ended(_) -> actor.continue(state)
  }
}

/// The worker sends the request as soon as the owner starts, so a failure
/// inside the owner may follow a request the provider received.
fn fail_stream(
  state: State,
  problem: error.Error,
) -> actor.Next(State, Message) {
  finish(
    perform_cleanup(state),
    stream_types.StreamFailed(problem, stream_types.MayHaveReachedProvider),
  )
}

fn handle_eof(state: State) -> actor.Next(State, Message) {
  case state.ending {
    ReadingToEnd(..) | Ended(_) -> actor.continue(state)
    Open ->
      case sse.finish(state.framer) {
        Error(problem) -> fail_stream(state, problem)
        Ok(_) ->
          fail_stream(
            state,
            error.Protocol("Unexpected EOF before stream completed"),
          )
      }
  }
}

fn handle_timer(
  state: State,
  timeout: error.Timeout,
) -> actor.Next(State, Message) {
  case state.ending {
    ReadingToEnd(..) | Ended(_) -> actor.continue(state)
    Open -> {
      observe.emit(state.context, telemetry.Deadline, case timeout {
        error.WholeCall -> telemetry.WholeCallExpired
        error.FirstToken -> telemetry.FirstTokenExpired
        error.IdleGap -> telemetry.IdleGapExpired
      })
      fail_stream(state, error.DeadlineExceeded(timeout))
    }
  }
}

/// The owner holds two kinds of monitor: one on its creator for its whole
/// life, and one on the reader of the pending read. Only the creator's exit
/// ends the call. A reader's exit loses that reader's read and nothing else,
/// so another holder of the handle can keep reading.
fn handle_down(state: State, down: process.Down) -> actor.Next(State, Message) {
  case down, state.pending_read {
    process.ProcessDown(monitor:, ..), _ if monitor == state.consumer_monitor -> {
      let cleaned = perform_cleanup(state)
      // A latched outcome still reaches a reader already waiting.
      case state.ending {
        ReadingToEnd(outcome, backstop) -> {
          process.cancel_timer(backstop)
          deliver_to_pending(cleaned, outcome)
        }
        Open | Ended(_) -> Nil
      }
      actor.stop()
    }
    process.ProcessDown(monitor:, ..), Some(pending)
      if monitor == pending.monitor
    -> actor.continue(State(..state, pending_read: None))
    _, _ -> actor.continue(state)
  }
}

/// Restarts the idle-gap timer once the first progress event arrived.
fn touch_idle_timer(state: State) -> State {
  case state.observed.output_started, state.ending {
    True, Open -> {
      cancel(state.idle_timer)
      State(
        ..state,
        idle_timer: option.map(state.timeouts.idle_gap, fn(ms) {
          process.send_after(state.self_subject, ms, TimerFired(error.IdleGap))
        }),
      )
    }
    _, _ -> state
  }
}

fn cancel(timer: Option(process.Timer)) -> Nil {
  case timer {
    Some(t) -> {
      process.cancel_timer(t)
      Nil
    }
    None -> Nil
  }
}

fn perform_cleanup(state: State) -> State {
  case state.transport_closed {
    True -> state
    False -> {
      cancel(state.whole_call_timer)
      cancel(state.first_token_timer)
      cancel(state.idle_timer)
      state.transport.close()
      observe.emit(state.context, telemetry.Cleanup, telemetry.TransportClosed)
      State(
        ..state,
        transport_closed: True,
        whole_call_timer: None,
        first_token_timer: None,
        idle_timer: None,
      )
    }
  }
}

fn terminal_outcome_name(terminal: TerminalOutcome) -> telemetry.Outcome {
  case terminal {
    stream_types.StreamFinished(stream_types.CompletedText(_)) ->
      telemetry.Answered
    stream_types.StreamFinished(stream_types.Refused(_)) -> telemetry.Refused
    stream_types.StreamFinished(stream_types.CompletedToolCalls(..)) ->
      telemetry.ToolsRequested
    stream_types.StreamFinished(stream_types.OutputLimited(_, _)) ->
      telemetry.OutputLimited
    stream_types.StreamFinished(stream_types.UnrecognizedStop(..)) ->
      telemetry.UnrecognizedStop
    stream_types.StreamFailed(_, _) -> telemetry.Failed
    stream_types.StreamCancelledLocally -> telemetry.CallCancelled
  }
}

fn if_needed_request_bytes(state: State) -> actor.Next(State, Message) {
  case state.ending, state.transport_closed {
    Open, False ->
      case
        !state.outstanding_read_credit
        && {
          state.queue_count == 0
          || state.queue_count < state.limits.queue_count_limit / 2
        }
      {
        True -> {
          state.transport.request_more()
          actor.continue(State(..state, outstanding_read_credit: True))
        }
        False -> actor.continue(state)
      }
    _, _ -> actor.continue(state)
  }
}

/// Checks how the provider ended. An error is the failure to report: its own,
/// or a finished reply that is not acceptable.
fn admit(
  state: State,
  terminal: adapter.Terminal,
) -> Result(stream_types.Outcome, error.Error) {
  case terminal {
    adapter.Text(text:) ->
      call_admission.validate_text(state.limits, text)
      |> result.map(fn(_) { stream_types.CompletedText(text) })
    adapter.ToolCalls(text:, calls:, response_id:, provider_data:) -> {
      use Nil <- result.try(call_admission.validate_text(state.limits, text))
      use Nil <- result.try(call_admission.validate_metadata(
        state.limits,
        calls,
        response_id,
        provider_data,
      ))
      use issues <- result.try(call_admission.admit(
        calls,
        state.admitted_tools,
        state.limits,
        state.tool_call_checks,
      ))
      Ok(stream_types.CompletedToolCalls(
        text,
        calls,
        response_id,
        provider_data,
        issues,
      ))
    }
    adapter.OutputLimited(partial_text: text, partial_calls: calls) -> {
      use Nil <- result.try(call_admission.validate_text(state.limits, text))
      use Nil <- result.try(call_admission.validate_metadata(
        state.limits,
        calls,
        None,
        None,
      ))
      use Nil <- result.try(validate_partial_calls(state.limits, calls))
      Ok(stream_types.OutputLimited(text, calls))
    }
    adapter.UnrecognizedStop(reason:, partial_text: text, partial_calls: calls) -> {
      use Nil <- result.try(call_admission.validate_text(state.limits, reason))
      use Nil <- result.try(call_admission.validate_text(state.limits, text))
      use Nil <- result.try(call_admission.validate_metadata(
        state.limits,
        calls,
        None,
        None,
      ))
      use Nil <- result.try(validate_partial_calls(state.limits, calls))
      Ok(stream_types.UnrecognizedStop(reason, text, calls))
    }
    adapter.Refusal(reason:) ->
      call_admission.validate_text(state.limits, reason)
      |> result.map(fn(_) { stream_types.Refused(reason) })
    adapter.Failed(problem) -> Error(problem)
  }
}

fn validate_partial_calls(
  limits: Limits,
  calls: List(message.ToolCall),
) -> Result(Nil, error.Error) {
  let count = list.length(calls)
  use Nil <- result.try(case count > limits.active_blocks_limit {
    True ->
      Error(error.LimitExceeded(
        limit.ActiveBlocks,
        limits.active_blocks_limit,
        count,
      ))
    False -> Ok(Nil)
  })
  list.try_fold(calls, 0, fn(prior, call) {
    let bytes = bit_array.byte_size(bit_array.from_string(call.arguments_json))
    use Nil <- result.try(case bytes > limits.argument_bytes_per_call_limit {
      True ->
        Error(error.LimitExceeded(
          limit.ArgumentBytesPerCall,
          limits.argument_bytes_per_call_limit,
          bytes,
        ))
      False -> Ok(Nil)
    })
    let total = prior + bytes
    case total > limits.total_argument_bytes_limit {
      True ->
        Error(error.LimitExceeded(
          limit.TotalArgumentBytes,
          limits.total_argument_bytes_limit,
          total,
        ))
      False -> Ok(total)
    }
  })
  |> result.replace(Nil)
}

/// Content the model produced. Usage reports and unrecognized events do
/// not end the first-token wait and are not partial output.
fn is_semantic_progress(progress: message.Progress) -> Bool {
  case progress {
    message.UnrecognizedEvent(_, _) | message.UsageUpdate(_) -> False
    _ -> True
  }
}

fn size_of_progress(progress: message.Progress) -> Int {
  case progress {
    message.TextDelta(id, t)
    | message.RefusalDelta(id, t)
    | message.ReasoningDelta(id, t)
    | message.ToolArgumentsDelta(id, t) ->
      bit_array.byte_size(bit_array.from_string(id))
      + bit_array.byte_size(bit_array.from_string(t))
      + 32
    // Never queued.
    message.UsageUpdate(_) -> 0
    message.UnrecognizedEvent(provider_name, e) ->
      bit_array.byte_size(bit_array.from_string(provider_name))
      + bit_array.byte_size(bit_array.from_string(e))
      + 16
  }
}
