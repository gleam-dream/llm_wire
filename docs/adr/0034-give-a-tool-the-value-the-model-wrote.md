# Give a tool the value the model wrote

<a id="adr-0034"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

[ADR 0021](0021-send-files-optional-answer-fields-and-unstored-responses.md) says that a tool's arguments reach the caller exactly as the model wrote them. For Gemini that was not so. OpenAI and Anthropic send the arguments as text, but Gemini sends them as JSON inside its reply. The reducer read that reply through native floats and wrote the arguments again, so `9007199254740993.0` became `9007199254740992.0` with no error.

## Decision

- **A tool gets the same JSON value, not always the same text, on every provider.** Every number is exact. `1.0` and `1.00` are the same value, and Gemini's come out as `1`. A minus zero comes out as `0`: it is the same number. JSON Blueprint defines when two numbers are the same. For a whole value, `llm_wire/internal/json_value` adds that the order of an object's members does not count; classification uses the same definition. When Blueprint gets an equality of values, it replaces that definition. The owner ruled this on 2026-12-23.
- **The Gemini reducer reads each reply with Blueprint's exact JSON values.** No number passes through a float, neither in the arguments nor in the raw parts that go back to Gemini.
- **A repeated name inside one object is refused.** Blueprint does not read such JSON, and which of the two values the model meant cannot be known.
- Rejected: keep Gemini's own text. It needs a second JSON reader that finds where the arguments start and end, and no tool can use the difference.
- A stored turn is still checked against its raw parts by value, because an earlier version may have stored it.

## Side effects and evidence

- The text of a number in `arguments_json` can differ from Gemini's, and a reply with a repeated name fails with `error.Protocol`.
- One function in the same module decides whether a text is a JSON object, with the same exact values. It serves the arguments that go back to Gemini or Anthropic, a tool result for Gemini, and a Gemini reply scripted with `llm_wire/testing`. A text that is no object, or that repeats a name, is sent as a string inside an object.
- Decimals cost more than before. An event with 80,000 small integers takes about 20 ms, and one with 80,000 decimals such as `-46.633308` about 0.8 seconds, where the reducer took about 0.1 seconds before. The time grows in proportion to the count. Nearly all of it is in JSON Blueprint 4.0.0, which writes a decimal as text with functions made for any Unicode text (`decimal_text` in `json/blueprint/value`). The reducer writes each number twice, once for the arguments and once for the raw part. The cure belongs in Blueprint. `test/llm_wire_google_large_arguments_test.gleam` bounds the work for each number.
- `test/llm_wire_google_test.gleam` sends numbers that no float holds through a call, the tool's codec, the raw part and the next request, signed and unsigned, and refuses a repeated name. It also replays turns whose two copies are written differently.
