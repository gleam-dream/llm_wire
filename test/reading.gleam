//// Reads a reply one event at a time with a built-in reducer, and keeps what
//// the events showed, as the owner does.

import gleam/option.{type Option, None, Some}
import llm_wire/error.{type Error}
import llm_wire/internal/adapter
import llm_wire/internal/anthropic
import llm_wire/internal/google
import llm_wire/internal/limits.{type Limits}
import llm_wire/internal/openai
import llm_wire/internal/stream_types.{type Observed, Observed}
import llm_wire/message.{type Progress, type Usage}

pub opaque type Reading {
  Reading(at: At, observed: Observed)
}

type At {
  Open(adapter.Reducer)
  Over(adapter.Terminal)
}

pub fn openai(limits: Limits) -> Reading {
  start(adapter.reducer(openai.new(limits), openai.step))
}

pub fn anthropic(limits: Limits) -> Reading {
  start(adapter.reducer(anthropic.new(limits), anthropic.step))
}

pub fn google(limits: Limits) -> Reading {
  start(adapter.reducer(google.new(limits), google.step))
}

fn start(reducer: adapter.Reducer) -> Reading {
  Reading(Open(reducer), stream_types.nothing_observed)
}

pub fn step(
  reading: Reading,
  event: adapter.Event,
) -> Result(#(Reading, List(Progress)), Error) {
  let assert Open(reducer) = reading.at as "the reply had ended"
  let adapter.Step(progress:, hosted_tool:, next:) = reducer.step(event)
  let observed = stream_types.with_counts(reading.observed, progress)
  let hosted_tool = observed.hosted_tool || hosted_tool
  let observed = Observed(..observed, hosted_tool:)
  case next {
    adapter.Continue(reducer) ->
      Ok(#(Reading(Open(reducer), observed), progress))
    adapter.Ended(terminal) ->
      Ok(#(Reading(Over(terminal), observed), progress))
    adapter.Rejected(problem) -> Error(problem)
  }
}

pub fn terminal(reading: Reading) -> Option(adapter.Terminal) {
  case reading.at {
    Open(_) -> None
    Over(terminal) -> Some(terminal)
  }
}

/// The last counts the events showed.
pub fn usage(reading: Reading) -> Option(Usage) {
  reading.observed.usage
}

pub fn hosted_tool(reading: Reading) -> Bool {
  reading.observed.hosted_tool
}
