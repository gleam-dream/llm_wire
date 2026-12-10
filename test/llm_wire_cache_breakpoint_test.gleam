//// Prompt-cache breakpoints (ADR 0031). Anthropic marks the last block of
//// each covered prefix with `cache_control`; OpenAI and Google send the same
//// bytes with and without breakpoints; preparation refuses an invalid list
//// on every provider before anything is sent.

import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import json/blueprint/codec
import llm_wire
import llm_wire/anthropic
import llm_wire/cache.{CacheBreakpoint, FiveMinutes, OneHour}
import llm_wire/error
import llm_wire/google
import llm_wire/message
import llm_wire/openai
import llm_wire/provider
import llm_wire/testing
import simplifile
import tool_fixtures

const five = "\"cache_control\":{\"type\":\"ephemeral\"}"

const hour = "\"cache_control\":{\"type\":\"ephemeral\",\"ttl\":\"1h\"}"

fn anthropic_config() -> llm_wire.Config {
  anthropic.new("test-key") |> anthropic.config
}

fn configs() -> List(#(String, llm_wire.Config)) {
  [
    #("openai", openai.new("test-key") |> openai.config),
    #("anthropic", anthropic_config()),
    #("google", google.new("test-key") |> google.config),
  ]
}

fn tool_turn() -> message.AssistantTurn {
  message.AssistantTurn(
    provider: None,
    text: "Checking both.",
    calls: [
      message.tool_call("call_1", "lookup", "{\"q\":\"a\"}"),
      message.tool_call("call_2", "lookup", "{\"q\":\"b\"}"),
    ],
    response_id: None,
    provider_data: None,
  )
}

/// A tool round: system prompt, question, a turn with two calls, their
/// results given out of call order, and a follow-up question.
fn conversation() -> List(message.Message) {
  [
    llm_wire.system("You are terse."),
    llm_wire.user("Look up a and b."),
    message.Assistant(tool_turn()),
    message.ToolResult("call_2", "B"),
    message.ToolResult("call_1", "A"),
    llm_wire.user("And now?"),
  ]
}

fn agent_request() -> llm_wire.Request(String) {
  llm_wire.request("model-test", conversation())
  |> llm_wire.with_tools([
    tool_fixtures.string_field_tool("lookup", "q"),
    tool_fixtures.string_field_tool("search", "q"),
  ])
}

fn body(
  config: llm_wire.Config,
  request: llm_wire.Request(o),
) -> Result(String, error.PrepareError) {
  case llm_wire.prepare(config, request) {
    Ok(prepared) -> Ok(llm_wire.request_json(prepared))
    Error(problem) -> Error(problem)
  }
}

fn refused(
  config: llm_wire.Config,
  request: llm_wire.Request(o),
) -> error.CacheBreakpointProblem {
  let assert Error(error.InvalidRequest(error.InvalidCacheBreakpoint(problem))) =
    body(config, request)
  problem
}

// --- Anthropic ----------------------------------------------------------------

pub fn anthropic_body_matches_the_pinned_fixture_test() {
  let request =
    agent_request()
    |> llm_wire.with_cache_breakpoints([
      CacheBreakpoint(after: 0, ttl: OneHour),
      CacheBreakpoint(after: 4, ttl: FiveMinutes),
      CacheBreakpoint(after: 6, ttl: FiveMinutes),
    ])
  let assert Ok(json) = body(anthropic_config(), request)
  let assert Ok(expected) =
    simplifile.read("test/fixtures/cache-breakpoints-anthropic.request.txt")
  json |> should.equal(string.trim(expected))
}

pub fn after_zero_marks_the_system_prompt_as_a_block_test() {
  let request =
    agent_request()
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(0, FiveMinutes)])
  let assert Ok(json) = body(anthropic_config(), request)
  string.contains(
    json,
    "\"system\":[{\"type\":\"text\",\"text\":\"You are terse.\","
      <> five
      <> "}]",
  )
  |> should.be_true
  count(json, "cache_control") |> should.equal(1)
}

pub fn after_zero_without_a_system_prompt_marks_the_last_tool_test() {
  let request =
    llm_wire.request("model-test", [llm_wire.user("Hi")])
    |> llm_wire.with_tools([
      tool_fixtures.string_field_tool("lookup", "q"),
      tool_fixtures.string_field_tool("search", "q"),
    ])
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(0, OneHour)])
  let assert Ok(json) = body(anthropic_config(), request)
  let assert Ok(#(_, last_tool)) =
    string.split_once(json, "\"name\":\"search\"")
  string.contains(last_tool, hour) |> should.be_true
  count(json, "cache_control") |> should.equal(1)
  string.contains(json, "\"system\"") |> should.be_false
}

pub fn a_marked_string_message_becomes_one_text_block_test() {
  let request =
    llm_wire.request("model-test", [
      llm_wire.user("Hi"),
      llm_wire.assistant("Hello"),
    ])
    |> llm_wire.with_cache_breakpoints([
      CacheBreakpoint(1, OneHour),
      CacheBreakpoint(2, FiveMinutes),
    ])
  let assert Ok(json) = body(anthropic_config(), request)
  string.contains(
    json,
    "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Hi\","
      <> hour
      <> "}]}",
  )
  |> should.be_true
  string.contains(
    json,
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Hello\","
      <> five
      <> "}]}",
  )
  |> should.be_true
}

pub fn a_marked_tool_turn_marks_its_last_call_test() {
  let request =
    agent_request()
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(3, FiveMinutes)])
  let assert Ok(json) = body(anthropic_config(), request)
  string.contains(
    json,
    "\"id\":\"call_2\",\"name\":\"lookup\",\"input\":{\"q\":\"b\"},"
      <> five
      <> "}",
  )
  |> should.be_true
  count(json, "cache_control") |> should.equal(1)
}

pub fn a_marked_parts_message_marks_its_last_part_test() {
  let request =
    llm_wire.request("model-test", [
      message.UserParts([
        message.TextPart("Read this."),
        message.InlineFilePart("application/pdf", "a.pdf", "JVBERg=="),
      ]),
    ])
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(1, FiveMinutes)])
  let assert Ok(json) = body(anthropic_config(), request)
  string.contains(json, "\"title\":\"a.pdf\"," <> five <> "}]")
  |> should.be_true
  count(json, "cache_control") |> should.equal(1)
}

fn replayed(blocks: List(String), text: String) -> message.Message {
  message.Assistant(message.AssistantTurn(
    provider: Some(message.Anthropic),
    text:,
    calls: [],
    response_id: None,
    provider_data: Some(json.to_string(json.array(blocks, json.string))),
  ))
}

const thinking_block =
  "{\"type\":\"thinking\",\"thinking\":\"t\",\"signature\":\"s\"}"

pub fn a_replayed_turn_marks_its_last_text_block_test() {
  let request =
    llm_wire.request("model-test", [
      llm_wire.user("Hi"),
      replayed(
        [thinking_block, "{\"type\":\"text\",\"text\":\"Hello\"}"],
        "Hello",
      ),
    ])
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(2, FiveMinutes)])
  let assert Ok(json) = body(anthropic_config(), request)
  string.contains(
    json,
    thinking_block <> ",{\"type\":\"text\",\"text\":\"Hello\"," <> five <> "}]",
  )
  |> should.be_true
}

/// A kept text block with members out of order, a member this version does
/// not know, a number written `1.50` and nested values (ADR 0031 amends
/// ADR 0024 for this one appended member).
const kept_text_block =
  "{\"text\":\"Hello\", \"type\":\"text\",\"x_annotations\":{\"score\":1.50,\"tags\":[\"a\",null]}}"

pub fn a_marked_replayed_text_keeps_every_member_byte_for_byte_test() {
  let request =
    llm_wire.request("model-test", [
      llm_wire.user("Hi"),
      replayed([thinking_block, kept_text_block], "Hello"),
    ])
  let assert Ok(plain) = body(anthropic_config(), request)
  let assert Ok(marked) =
    body(
      anthropic_config(),
      request
        |> llm_wire.with_cache_breakpoints([CacheBreakpoint(2, OneHour)]),
    )
  // Without a mark the kept blocks go back exactly as kept.
  string.contains(plain, thinking_block <> "," <> kept_text_block <> "]")
  |> should.be_true
  // With one, the kept text is unchanged up to its closing brace, and the
  // only addition is the cache_control member.
  let kept_members = string.drop_end(kept_text_block, 1)
  string.contains(
    marked,
    thinking_block <> "," <> kept_members <> "," <> hour <> "}]",
  )
  |> should.be_true
  string.replace(marked, "," <> hour, "") |> should.equal(plain)
}

pub fn a_replayed_turn_ending_in_thinking_is_unmarkable_test() {
  let request =
    llm_wire.request("model-test", [
      llm_wire.user("Hi"),
      replayed(
        ["{\"type\":\"text\",\"text\":\"Hello\"}", thinking_block],
        "Hello",
      ),
    ])
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(2, FiveMinutes)])
  refused(anthropic_config(), request)
  |> should.equal(error.UnmarkableBlock(2))
}

pub fn an_empty_text_block_is_unmarkable_on_anthropic_only_test() {
  let request =
    llm_wire.request("model-test", [llm_wire.user("")])
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(1, FiveMinutes)])
  refused(anthropic_config(), request)
  |> should.equal(error.UnmarkableBlock(1))
  let assert Ok(_) = body(openai.new("test-key") |> openai.config, request)
}

pub fn a_request_without_breakpoints_has_no_mark_test() {
  let assert Ok(json) = body(anthropic_config(), agent_request())
  string.contains(json, "cache_control") |> should.be_false
  let assert Ok(cleared) =
    body(
      anthropic_config(),
      agent_request() |> llm_wire.with_cache_breakpoints([]),
    )
  cleared |> should.equal(json)
}

// --- OpenAI and Google ---------------------------------------------------------

pub fn openai_and_google_bytes_ignore_breakpoints_test() {
  let marked =
    agent_request()
    |> llm_wire.with_cache_breakpoints([
      CacheBreakpoint(0, OneHour),
      CacheBreakpoint(4, FiveMinutes),
      CacheBreakpoint(6, FiveMinutes),
    ])
  use #(name, config) <- list.each(configs())
  case name {
    "anthropic" -> Nil
    _ -> {
      let assert Ok(plain) = llm_wire.prepare(config, agent_request())
      let assert Ok(with_marks) = llm_wire.prepare(config, marked)
      llm_wire.request_json(with_marks)
      |> should.equal(llm_wire.request_json(plain))
      // The whole recorded exchange, headers included.
      testing.exchange(with_marks, testing.text("ok"))
      |> should.equal(testing.exchange(plain, testing.text("ok")))
    }
  }
}

// --- shared checks ---------------------------------------------------------------

fn refused_everywhere(
  breakpoints: List(cache.CacheBreakpoint),
  expected: error.CacheBreakpointProblem,
) -> Nil {
  let request = agent_request() |> llm_wire.with_cache_breakpoints(breakpoints)
  use #(_, config) <- list.each(configs())
  refused(config, request) |> should.equal(expected)
}

pub fn more_than_four_breakpoints_are_refused_test() {
  refused_everywhere(
    [
      CacheBreakpoint(0, FiveMinutes),
      CacheBreakpoint(2, FiveMinutes),
      CacheBreakpoint(3, FiveMinutes),
      CacheBreakpoint(4, FiveMinutes),
      CacheBreakpoint(6, FiveMinutes),
    ],
    error.TooManyBreakpoints(4),
  )
}

pub fn four_breakpoints_are_accepted_test() {
  let request =
    agent_request()
    |> llm_wire.with_cache_breakpoints([
      CacheBreakpoint(0, OneHour),
      CacheBreakpoint(2, OneHour),
      CacheBreakpoint(3, FiveMinutes),
      CacheBreakpoint(6, FiveMinutes),
    ])
  use #(_, config) <- list.each(configs())
  let assert Ok(_) = llm_wire.prepare(config, request)
}

pub fn a_position_outside_the_conversation_is_refused_test() {
  refused_everywhere(
    [CacheBreakpoint(7, FiveMinutes)],
    error.BreakpointOutOfRange(7, 6),
  )
  refused_everywhere(
    [CacheBreakpoint(-1, FiveMinutes)],
    error.BreakpointOutOfRange(-1, 6),
  )
}

pub fn a_repeated_position_is_a_duplicate_test() {
  refused_everywhere(
    [CacheBreakpoint(2, FiveMinutes), CacheBreakpoint(2, FiveMinutes)],
    error.DuplicateBreakpoint(2),
  )
}

pub fn positions_that_differ_only_by_system_messages_are_duplicates_test() {
  // The system message is index 0, so after 1 covers no more of the
  // conversation than after 0.
  refused_everywhere(
    [CacheBreakpoint(0, OneHour), CacheBreakpoint(1, FiveMinutes)],
    error.DuplicateBreakpoint(1),
  )
}

pub fn descending_positions_are_refused_test() {
  refused_everywhere(
    [CacheBreakpoint(4, FiveMinutes), CacheBreakpoint(2, FiveMinutes)],
    error.BreakpointsNotAscending(2),
  )
}

pub fn one_hour_after_five_minutes_is_refused_test() {
  refused_everywhere(
    [CacheBreakpoint(2, FiveMinutes), CacheBreakpoint(4, OneHour)],
    error.OneHourAfterFiveMinutes(4),
  )
}

pub fn an_empty_prefix_is_refused_test() {
  let request =
    llm_wire.request("model-test", [llm_wire.user("Hi")])
    |> llm_wire.with_cache_breakpoints([CacheBreakpoint(0, FiveMinutes)])
  use #(_, config) <- list.each(configs())
  refused(config, request) |> should.equal(error.NothingToCache(0))
}

pub fn the_refusal_describes_the_position_test() {
  error.describe_prepare_error(
    error.InvalidRequest(
      error.InvalidCacheBreakpoint(error.OneHourAfterFiveMinutes(4)),
    ),
  )
  |> should.equal(
    "Invalid request: invalid cache breakpoint: the breakpoint after 4 has a one-hour lifetime after a five-minute one",
  )
}

// --- the request value -----------------------------------------------------------

pub fn request_steps_keep_the_breakpoints_test() {
  let breakpoints = [CacheBreakpoint(1, OneHour)]
  let request =
    llm_wire.request("model-test", [llm_wire.user("Hi")])
    |> llm_wire.with_cache_breakpoints(breakpoints)
    |> llm_wire.with_max_tokens(10)
    |> llm_wire.append([llm_wire.assistant("Hello")])
    |> llm_wire.with_output(
      "answer",
      tool_fixtures.one_field("a", codec.string()),
    )
  llm_wire.cache_breakpoints(request) |> should.equal(breakpoints)
}

pub fn a_custom_adapter_receives_the_breakpoints_test() {
  let breakpoints = [
    CacheBreakpoint(0, OneHour),
    CacheBreakpoint(1, FiveMinutes),
  ]
  let config =
    provider.new(
      message.Custom("cache-reader"),
      "https://llm.example.test/v1",
      fn(request: provider.Request, _, _) {
        let encoded =
          list.map(request.cache_breakpoints, fn(breakpoint) {
            breakpoint.after
          })
        Ok(provider.encoded("/generate", string.inspect(encoded)))
      },
      fn() { panic as "not executed" },
    )
    |> provider.config
  let request =
    llm_wire.request("model-test", [llm_wire.user("Hi")])
    |> llm_wire.with_tools([tool_fixtures.string_field_tool("lookup", "q")])
    |> llm_wire.with_cache_breakpoints(breakpoints)
  body(config, request) |> should.equal(Ok("[0, 1]"))
}

fn count(haystack: String, needle: String) -> Int {
  list.length(string.split(haystack, needle)) - 1
}
