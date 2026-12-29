# Put usage first in every outcome

<a id="adr-0039"></a>

The owner of the project chose this on 2026-12-29.

A call that does not fail has one of five endings, and each carries the usage. The usage was the last field, at a different position from one ending to another. Gleam reads a field from a value of several variants only when every variant has it at the same position. An application that records the cost of a call had to match all five endings for one value.

## Decision

- **`usage` is the first field of every `Outcome`.** `outcome.usage` reads it without a match.
- **A new ending has it first too.**

## Costs

- Code that builds or matches an outcome without naming the fields must move the usage. The documentation of `Outcome` already said to read the fields by name.
- A second fact that belongs to every ending must be added to each of them.

## Rejected

- A record around every outcome, `Reply(outcome, usage, hosted_tool_seen)`. Every caller would match one level deeper, also one that does not read the usage. LLM Wire has no option that turns a hosted tool on, so that field would serve few calls. Consider the record again when a second fact belongs to every ending.

## Evidence

- `every_ending_gives_its_usage_without_a_match_test` in `test/llm_wire_last_usage_test.gleam` reads `outcome.usage` for the five endings.
