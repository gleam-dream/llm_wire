//// Opt-in live recording, never part of the gate. Run it with
//// `sh dev/record-live [scenario ...]`, which loads the keys from the
//// git-ignored `.env.local`. Each named scenario of `live_scenarios` (all by
//// default) calls the live provider once and writes its redacted cassette
//// to `test/cassettes/live/`. The first failure aborts that cassette and
//// stops the run; keys are read from the environment and never printed.

import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import http_gun
import http_gun/cassette
import live_scenarios.{type Scenario}
import llm_wire
import llm_wire/error
import simplifile

@external(erlang, "llm_wire_live_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "llm_wire_live_ffi", "arguments")
fn arguments() -> List(String)

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

pub fn main() -> Nil {
  let scenarios = case arguments() {
    [] -> Ok(live_scenarios.all())
    names ->
      list.try_map(names, fn(name) {
        live_scenarios.from_name(name) |> result.replace_error(name)
      })
  }
  case scenarios {
    Error(name) -> {
      io.println_error("Unknown scenario: " <> name)
      halt(2)
    }
    Ok(scenarios) ->
      case list.try_each(scenarios, record) {
        Ok(Nil) -> io.println("Recorded every scenario.")
        Error(Nil) -> halt(1)
      }
  }
}

fn key(scenario: Scenario) -> Result(String, Nil) {
  let variable = case
    live_scenarios.is_google(scenario),
    live_scenarios.is_anthropic(scenario)
  {
    True, _ -> "GEMINI_API_KEY"
    _, True -> "ANTHROPIC_API_KEY"
    False, False -> "OPENAI_API_KEY"
  }
  getenv(variable)
  |> result.map_error(fn(_) {
    io.println_error(variable <> " is not set; load .env.local first.")
  })
}

fn record(scenario: Scenario) -> Result(Nil, Nil) {
  use key <- result.try(key(scenario))
  let path = live_scenarios.path(scenario)
  let assert Ok(recorded) =
    cassette.record(
      live_scenarios.http(),
      path,
      cassette.options()
        |> cassette.with_max_bytes(1_000_000)
        |> cassette.replace_existing,
    )
  let outcome = case scenario, run_scenario(scenario, recorded.client, key) {
    // The expected outcome is the provider's status failure; anything else
    // fails the recording instead of writing a cassette.
    live_scenarios.GoogleUnknownModel,
      Error(llm_wire.Failure(error: error.Status(..) as status, ..))
    -> Ok("Status " <> string.inspect(status))
    live_scenarios.GoogleUnknownModel, Ok(line) ->
      Error("unexpected success: " <> line)
    _, Ok(line) -> Ok(line)
    _, Error(failure) -> Error(describe(failure))
  }
  let name = live_scenarios.name(scenario)
  let published = case outcome {
    Ok(line) -> {
      io.println(name <> ": " <> line)
      cassette.finish(recorded.recording, duration.seconds(5))
      |> result.map(fn(file) { io.println("  wrote " <> file) })
      |> result.map_error(fn(problem) {
        io.println_error("  " <> cassette.describe_finish_error(problem))
      })
    }
    Error(problem) -> {
      let _ = cassette.abort(recorded.recording)
      io.println_error(name <> " failed: " <> problem)
      Error(Nil)
    }
  }
  http_gun.stop(recorded.client)
  remove_staging(name)
  published
}

/// Runs one scenario's call and summarises its outcome.
fn run_scenario(
  scenario: Scenario,
  client: http_gun.Client,
  key: String,
) -> Result(String, llm_wire.Failure) {
  case scenario {
    live_scenarios.GoogleText ->
      llm_wire.run(client, live_scenarios.text_call(key))
      |> result.map(summary)
    live_scenarios.GoogleTool ->
      llm_wire.run(client, live_scenarios.tool_call(key))
      |> result.map(summary)
    live_scenarios.GoogleNullableNull | live_scenarios.GoogleNullableValue ->
      llm_wire.run(client, live_scenarios.nullable_call(scenario, key))
      |> result.map(summary)
    live_scenarios.GoogleWideSchema ->
      llm_wire.run(client, live_scenarios.wide_call(key))
      |> result.map(summary)
    live_scenarios.GoogleThinkingLevel
    | live_scenarios.GoogleThoughtLimit
    | live_scenarios.OpenAiThinkingLevel ->
      llm_wire.run(client, live_scenarios.thinking_call(scenario, key))
      |> result.map(summary)
    live_scenarios.GoogleFilePdf ->
      llm_wire.run(client, live_scenarios.google_pdf_call(key))
      |> result.map(summary)
    live_scenarios.GoogleUnknownModel ->
      llm_wire.run(client, live_scenarios.unknown_model_call(key))
      |> result.map(summary)
    live_scenarios.OpenAiFilePdf ->
      llm_wire.run(client, live_scenarios.pdf_call(key))
      |> result.map(summary)
    live_scenarios.OpenAiOptionalNull | live_scenarios.OpenAiOptionalValue ->
      llm_wire.run(client, live_scenarios.optional_call(scenario, key))
      |> result.map(summary)
    live_scenarios.OpenAiStoreFalse ->
      llm_wire.run(client, live_scenarios.store_call(key))
      |> result.map(summary)
    live_scenarios.OpenAiToolRound | live_scenarios.OpenAiToolRoundHigh ->
      live_scenarios.tool_round(scenario, client, key)
      |> result.map(fn(round) {
        case round {
          #(first, Some(second)) ->
            "then " <> summary(first) <> "\n  then " <> summary(second)
          #(first, None) -> "no tool call, so no follow-up: " <> summary(first)
        }
      })
    live_scenarios.OpenAiToolResultMedia
    | live_scenarios.GoogleToolResultMedia
    | live_scenarios.AnthropicToolResultMedia ->
      live_scenarios.tool_result_media_round(scenario, client, key)
      |> result.map(fn(round) {
        case round {
          #(first, Some(second)) ->
            "then " <> summary(first) <> "\n  then " <> summary(second)
          #(first, None) -> "no tool call, so no follow-up: " <> summary(first)
        }
      })
    live_scenarios.AnthropicThinkingPrefixChanged ->
      live_scenarios.thinking_prefix_round(client, key)
      |> result.try(fn(round) {
        // The fixed request must succeed. The stale one is expected to be
        // refused with a 400; any other failure (a 429, a transport error)
        // aborts the recording rather than keeping it as evidence.
        use answer <- result.try(round.answer)
        use refusal <- result.try(case round.refusal {
          Ok(outcome) -> Ok(summary(outcome))
          Error(llm_wire.Failure(error: error.Status(400, ..), ..) as failure) ->
            Ok(describe(failure))
          Error(failure) -> Error(failure)
        })
        Ok(
          "then "
          <> summary(round.paris)
          <> "\n  then "
          <> summary(round.rome)
          <> "\n  without the stale thinking: "
          <> summary(answer)
          <> "\n  with it: "
          <> refusal,
        )
      })
    _ ->
      llm_wire.run(client, live_scenarios.structured_call(scenario, key))
      |> result.map(summary)
  }
}

/// An aborted recording leaves its staging directory (`<file>.http-gun-*`)
/// next to the destination; remove it so a failed run leaves nothing.
fn remove_staging(name: String) -> Nil {
  let directory = "test/cassettes/live"
  let prefix = name <> ".json.http-gun-"
  case simplifile.read_directory(directory) {
    Ok(entries) ->
      list.each(entries, fn(entry) {
        case string.starts_with(entry, prefix) {
          True -> {
            let _ = simplifile.delete(directory <> "/" <> entry)
            Nil
          }
          False -> Nil
        }
      })
    Error(_) -> Nil
  }
}

fn summary(outcome: llm_wire.Outcome(o)) -> String {
  case outcome {
    llm_wire.Answer(output:, ..) -> "Answer " <> string.inspect(output)
    llm_wire.NeedsTools(turn:, ..) ->
      "NeedsTools "
      <> string.inspect(
        list.map(turn.calls, fn(c) { #(c.name, c.arguments_json) }),
      )
    llm_wire.OutputLimited(partial_text:, ..) ->
      "OutputLimited " <> string.inspect(partial_text)
    llm_wire.Refused(reason:, ..) -> "Refused " <> reason
    llm_wire.UnrecognizedStop(reason:, partial_text:, ..) ->
      "UnrecognizedStop " <> reason <> " " <> string.inspect(partial_text)
  }
  <> " usage "
  <> string.inspect(case outcome {
    llm_wire.Answer(usage:, ..)
    | llm_wire.NeedsTools(usage:, ..)
    | llm_wire.OutputLimited(usage:, ..)
    | llm_wire.Refused(usage:, ..)
    | llm_wire.UnrecognizedStop(usage:, ..) -> usage
  })
}

/// A provider's error body explains a rejected schema. An authentication
/// error body may quote part of the key, so only its status is shown.
fn describe(failure: llm_wire.Failure) -> String {
  case failure.error {
    error.Status(code, _, _, _, _) if code == 401 || code == 403 ->
      "HTTP " <> int.to_string(code)
    error.Status(code, _, _, body, _) ->
      "HTTP " <> int.to_string(code) <> " " <> string.slice(body, 0, 1500)
    _ -> llm_wire.describe_failure(failure)
  }
}
