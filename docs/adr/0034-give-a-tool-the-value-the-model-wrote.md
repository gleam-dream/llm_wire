# Give a tool the value the model wrote

<a id="adr-0034"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

[ADR 0021](0021-send-files-optional-answer-fields-and-unstored-responses.md) says that a tool's arguments reach the caller exactly as the model wrote them. For Gemini that was not so. OpenAI and Anthropic send the arguments as text, but Gemini sends them as JSON inside its reply. The reducer read that reply through native floats and wrote the arguments again, so `9007199254740993.0` became `9007199254740992.0` with no error.

## Decision

- **A tool gets the same value, not always the same text.** Every number is exact. `1.0` and `1.00` are the same value, and Gemini's come out as `1`. The owner ruled this on 2026-12-23.
- **The Gemini reducer reads each reply with Blueprint's exact JSON values.** No number passes through a float, neither in the arguments nor in the raw parts that go back to Gemini.
- **A repeated name inside one object is refused.** Blueprint does not read such JSON, and which of the two values the model meant cannot be known.
- Rejected: keep Gemini's own text. It needs a second JSON reader that finds where the arguments start and end, and no tool can use the difference.
- A stored turn is still checked against its raw parts by value, because an earlier version may have stored it.
