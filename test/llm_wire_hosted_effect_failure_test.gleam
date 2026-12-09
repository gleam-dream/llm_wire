//// A provider-reported failure after a provider-hosted effect started
//// leaves that effect's outcome unknown, so the call may have done work:
//// its send evidence is MaybeSent, not Completed.

import http_test_helpers
import llm_wire
import llm_wire/anthropic as anthropic_options
import llm_wire/error
import llm_wire/message
import llm_wire/testing

fn prepared() -> llm_wire.Prepared(String) {
  let settings =
    anthropic_options.new("synthetic-hosted-key") |> anthropic_options.config
  let assert Ok(call) =
    llm_wire.prepare(
      settings,
      llm_wire.request("fixture", [message.User("search the web")]),
    )
  call
}

const message_start =
  "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}\n\n"

const hosted_tool_started =
  "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_1\",\"name\":\"web_search\"}}\n\n"

const provider_error =
  "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"failure\"}}\n\n"

pub fn an_error_after_a_hosted_tool_started_may_have_had_effects_test() {
  let assert Error(failure) =
    http_test_helpers.run_reply(
      prepared(),
      testing.events([message_start, hosted_tool_started, provider_error]),
    )
  let assert error.Provider(..) = failure.error
  assert failure.sent == llm_wire.MaybeSent
}

pub fn an_error_without_a_hosted_tool_completes_the_response_test() {
  let assert Error(failure) =
    http_test_helpers.run_reply(
      prepared(),
      testing.events([message_start, provider_error]),
    )
  let assert error.Provider(..) = failure.error
  assert failure.sent == llm_wire.Completed
}
