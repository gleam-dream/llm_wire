import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/time/duration.{type Duration}
import llm_wire/error.{type Error}
import llm_wire/internal/error_body
import llm_wire/message.{type Progress, type ToolCall, type Usage}
import llm_wire/tool.{type ToolCallIssue}

/// Admitted outcomes, converted to public outcomes at the facade.
pub type Outcome {
  CompletedText(text: String)
  Refused(reason: String)
  /// `issues` is what the runtime's terminal admission found in the calls.
  CompletedToolCalls(
    text: String,
    calls: List(ToolCall),
    response_id: Option(String),
    provider_data: Option(String),
    issues: List(ToolCallIssue),
  )
  OutputLimited(partial_text: String, partial_calls: List(ToolCall))
  /// The provider ended with a stop reason the adapter does not know.
  UnrecognizedStop(
    reason: String,
    partial_text: String,
    partial_calls: List(ToolCall),
  )
}

/// How far the request and its reply got when the call ended.
pub type Delivery {
  NoRequestSent
  MayHaveReachedProvider
  /// The provider finished its response, with an error or invalid content, or
  /// it refused the call with an error status.
  ResponseCompleted
}

/// Why a call ended without a usable reply, and how far it had got.
pub type Broken {
  Broken(error: Error, delivery: Delivery)
}

pub type TerminalOutcome {
  StreamFinished(outcome: Outcome)
  StreamFailed(error: Error, delivery: Delivery)
  StreamCancelledLocally
}

pub type ReadResult {
  NextProgress(Progress)
  StreamTerminal(TerminalOutcome, observed: Observed)
}

/// Facts learned during a call. They stay true however it ends.
pub type Observed {
  Observed(
    /// The last usage the provider reported.
    usage: Option(Usage),
    /// A tool that the provider runs itself started.
    hosted_tool: Bool,
    /// The first piece of output was accepted.
    output_started: Bool,
  )
}

/// An answer with an error status. The status and the wait are known at its
/// head. `body` is what has arrived of the body.
pub type ErrorReply {
  ErrorReply(status: Int, retry_after: Option(Duration), body: BitArray)
}

pub const nothing_observed =
  Observed(usage: None, hosted_tool: False, output_started: False)

/// A provider that reports a count below zero has not reported a usage.
pub fn has_negative_count(usage: Usage) -> Bool {
  [
    usage.input_tokens,
    usage.output_tokens,
    usage.total_tokens,
    option.unwrap(usage.thought_tokens, 0),
    option.unwrap(usage.cache_read_tokens, 0),
    option.unwrap(usage.cache_write_tokens, 0),
  ]
  |> list.any(fn(count) { count < 0 })
}

/// Adds the counts in `progress`: each update replaces the last.
pub fn with_counts(observed: Observed, progress: List(Progress)) -> Observed {
  let usage =
    list.fold(progress, observed.usage, fn(last, item) {
      case item {
        message.UsageUpdate(usage) -> Some(usage)
        _ -> last
      }
    })
  Observed(..observed, usage:)
}

/// What a call reports that failed while an error reply was read. The
/// provider's refusal says what to do next, so it outranks what then broke its
/// body off. A caller who cancelled knows why the call ended.
pub fn reported(broken: Broken, error_reply: Option(ErrorReply)) -> Broken {
  case broken.error, error_reply {
    error.Cancelled, _ | _, None -> broken
    _, Some(reply) -> error_status(reply, error.CutBody)
  }
}

/// Every `error.Status` is built here. The status refused the call, so the
/// provider has answered, also when the body of the reply broke off. `body`
/// says whether it did: only the code that reads the body knows.
pub fn error_status(
  reply: ErrorReply,
  body: fn(String) -> error.ErrorBody,
) -> Broken {
  let text = error_body.text(reply.body)
  let #(code, message) = error_body.read(text)
  let error =
    error.Status(
      status: reply.status,
      code:,
      message:,
      body: body(text),
      retry_after: reply.retry_after,
    )
  Broken(error:, delivery: ResponseCompleted)
}

pub type ReadError {
  StreamClosed
  ConcurrentReadConflict
  OwnerUnavailable
  ReadTimeout
}

pub type CloseOutcome {
  ConsumerClosed
  AlreadyTerminal
}
