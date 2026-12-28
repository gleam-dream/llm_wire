//// Tools and the conversation: declare tools from a codec, a contract or a
//// JSON Schema, report invalid tool calls, answer a call with an image,
//// persist history and turns, and mark the stable prefix for the provider's
//// prompt cache.

import gleam/dynamic/decode
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import json/blueprint/codec
import json/blueprint/contract
import llm_wire
import llm_wire/anthropic
import llm_wire/cache
import llm_wire/error
import llm_wire/limit
import llm_wire/message
import llm_wire/openai
import llm_wire/testing
import llm_wire/tool
import usage_support.{prepared, scripted}

fn city_codec() -> codec.Codec(String) {
  use <- codec.record
  use city <- codec.field("city", codec.string(), get: fn(city) { city })
  codec.build(city)
}

pub fn main() -> Nil {
  // `tool.new` is for declarations in source code; `from_contract` and
  // `from_json_schema` take runtime data and return a typed error.
  let declared = tool.new("temperature", "Current temperature", city_codec())
  let assert Ok(city_contract) = contract.from_codec(city_codec())
  let assert Ok(from_contract) =
    tool.from_contract("lookup", "Lookup", city_contract)
  let assert Ok(from_schema) =
    tool.from_json_schema(
      "search",
      "Search",
      json.object([
        #("type", json.string("object")),
        #(
          "properties",
          json.object([#("q", json.object([#("type", json.string("string"))]))]),
        ),
        #("required", json.array(["q"], json.string)),
        #("additionalProperties", json.bool(False)),
      ]),
    )

  let config = openai.new("sk-example") |> openai.config
  let request =
    llm_wire.request("gpt-5", [llm_wire.user("How warm is Paris?")])
    |> llm_wire.with_tools([declared, from_contract, from_schema])
  let call = prepared(config, request)

  // The model asks for a tool; the caller answers it and appends the turn.
  let wants_tool =
    testing.events_for(
      message.OpenAI,
      testing.tool_calls("", [
        testing.tool_call("call_1", "temperature", "{\"city\":\"Paris\"}"),
      ]),
    )
  let assert Ok(llm_wire.NeedsTools(turn:, ..)) = {
    use client <- scripted([testing.exchange(call, wants_tool)])
    llm_wire.run(client, call)
  }
  let assert [tool_call] = turn.calls
  let assert Ok("Paris") = tool.decode_arguments(tool_call, city_codec())
  let history = [
    llm_wire.user("How warm is Paris?"),
    message.Assistant(turn),
    llm_wire.tool_result(tool_call, "21"),
  ]

  // Persist a conversation as JSON and read it back unchanged.
  let stored = json.to_string(json.array(history, message.to_json))
  let assert Ok(restored) = json.parse(stored, decode.list(message.decoder()))
  let assert True = restored == history
  io.println("stored " <> int_string(list.length(restored)) <> " messages")

  // A turn persists on its own, or as text and calls kept by the application.
  let turn_json = json.to_string(message.turn_to_json(turn))
  let assert Ok(same_turn) = json.parse(turn_json, message.turn_decoder())
  let assert True = same_turn == turn
  let replay_json = json.to_string(message.turn_replay_to_json(turn))
  let assert Ok(replayed) =
    json.parse(replay_json, message.turn_replay_decoder(turn.text, turn.calls))
  let assert True = replayed == turn

  // With `ReportInvalidToolCalls`, a call to an unknown tool comes back with
  // the others and is listed in `issues`.
  let lenient =
    config |> llm_wire.with_tool_call_checks(tool.ReportInvalidToolCalls)
  let lenient_call = prepared(lenient, request)
  let unknown =
    testing.events_for(
      message.OpenAI,
      testing.tool_calls("", [testing.tool_call("call_2", "nope", "{}")]),
    )
  let assert Ok(llm_wire.NeedsTools(issues: [issue], ..)) = {
    use client <- scripted([testing.exchange(lenient_call, unknown)])
    llm_wire.run(client, lenient_call)
  }
  io.println("issue: " <> tool.describe_issue(issue))

  image_tool_result()
  cache_breakpoints([declared, from_contract, from_schema])
}

/// A tool can answer with media: a screenshot tool with the image the model
/// should see, a report tool with a PDF. Its result is built from the same
/// content parts a user message uses, and the media stay inside the result
/// of the call that produced them: OpenAI `function_call_output` items,
/// Anthropic `tool_result` blocks, Google `functionResponse` parts. A
/// text-only tool keeps `llm_wire.tool_result`. Media ride every later
/// request, so raise the request bound for them.
fn image_tool_result() -> Nil {
  let screenshot = message.tool_call("call_9", "screenshot", "{}")
  let report = message.tool_call("call_10", "report", "{\"quarter\":3}")
  // The bytes the tools produced, such as a PNG from a VNC client.
  let png = <<137, 80, 78, 71, 13, 10, 26, 10>>
  let pdf = <<"%PDF-1.7":utf8>>
  let history = [
    llm_wire.user("What is on the screen, and how did Q3 go?"),
    message.Assistant(message.AssistantTurn(
      provider: None,
      text: "",
      calls: [screenshot, report],
      response_id: None,
      provider_data: None,
    )),
    llm_wire.tool_result_parts(screenshot, [
      message.TextPart("1024x768"),
      message.inline_image(mime_type: "image/png", bytes: png),
    ]),
    llm_wire.tool_result_parts(report, [
      message.inline_file(
        mime_type: "application/pdf",
        file_name: "q3.pdf",
        bytes: pdf,
      ),
    ]),
  ]
  let config =
    anthropic.new("sk-example")
    |> anthropic.config
    |> llm_wire.with_limit(limit.RequestBytes, 20_000_000)
  let body =
    llm_wire.request_json(prepared(
      config,
      llm_wire.request("claude-sonnet-4-5", history),
    ))
  let assert True =
    string.contains(
      body,
      "\"type\":\"tool_result\",\"tool_use_id\":\"call_9\",\"content\":[",
    )
  let assert True = string.contains(body, "\"type\":\"image\"")
  let assert True = string.contains(body, "\"type\":\"document\"")

  // A result with parts persists like any other message.
  let stored = json.to_string(json.array(history, message.to_json))
  let assert Ok(restored) = json.parse(stored, decode.list(message.decoder()))
  let assert True = restored == history
  io.println("a screenshot and a report went back inside their tool results")
}

/// Each round resends the tools, the system prompt and the history. Marking
/// where that prefix ends lets Anthropic read it from its cache; OpenAI and
/// Google leave the marks out and send the same request.
fn cache_breakpoints(tools: List(tool.Tool)) -> Nil {
  let conversation = [
    llm_wire.system("Answer in one line."),
    llm_wire.user("How warm is Paris?"),
    llm_wire.assistant("21 degrees."),
    llm_wire.user("And Lyon?"),
  ]
  let request =
    llm_wire.request("claude-sonnet-4-5", conversation)
    |> llm_wire.with_tools(tools)
    |> llm_wire.with_cache_breakpoints([
      // The tools and the system prompt change rarely: keep them an hour.
      cache.CacheBreakpoint(after: 0, ttl: cache.OneHour),
      // The history so far, for the next round.
      cache.CacheBreakpoint(
        after: list.length(conversation),
        ttl: cache.FiveMinutes,
      ),
    ])
  let config = anthropic.new("sk-ant-example") |> anthropic.config
  let body = llm_wire.request_json(prepared(config, request))
  let assert True = string.contains(body, "\"ttl\":\"1h\"")

  // Positions must ascend, and a one-hour mark cannot follow a five-minute
  // one; preparation refuses such a list on every provider.
  let reversed =
    request
    |> llm_wire.with_cache_breakpoints(
      list.reverse(llm_wire.cache_breakpoints(request)),
    )
  let assert Error(error.InvalidRequest(error.InvalidCacheBreakpoint(problem))) =
    llm_wire.prepare(config, reversed)
  let assert error.BreakpointsNotAscending(after: 0) = problem
  io.println(
    "cached prefix ends after message " <> int_string(list.length(conversation)),
  )
}

fn int_string(value: Int) -> String {
  json.to_string(json.int(value))
}
