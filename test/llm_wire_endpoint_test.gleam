//// Which endpoint addresses each call type accepts, side by side. How an
//// address is read is the same for all three; whether it needs a path and
//// where it may go unencrypted differ on purpose.

import gleam/list
import gleam/option.{None}
import json/blueprint/value
import llm_wire
import llm_wire/classify
import llm_wire/classify/question
import llm_wire/error
import llm_wire/message
import llm_wire/openai
import llm_wire/transcribe

type Accepted {
  Accepted(generation: Bool, classification: Bool, transcription: Bool)
}

const everywhere = Accepted(True, True, True)

const nowhere = Accepted(False, False, False)

pub fn an_address_is_read_the_same_way_by_every_call_type_test() {
  check([
    #("https://h.example/v1", everywhere),
    #("https://h.example:8080/v1", everywhere),
    #("https://[::1]:8080/v1", everywhere),
    #("https://h.example:/v1", everywhere),
    #("HTTPS://h.example/v1", everywhere),
    #(" https://h.example/v1 ", everywhere),
    #("https://h.example/v1\n", everywhere),
    #("", nowhere),
    #("h.example/v1", nowhere),
    #("ftp://h.example/v1", nowhere),
    #("https:///v1", nowhere),
    #("https://user@h.example/v1", nowhere),
    #("https://h.example/v1?key=secret", nowhere),
    #("https://h.example/v1#part", nowhere),
    #("https://h.example:0/v1", nowhere),
    #("https://h.example:65536/v1", nowhere),
    #("https://h.example/a b", nowhere),
    #("https://h.example/a\nb", nowhere),
  ])
}

/// Generation adds the provider's path to the address; the other two send
/// the address as it is.
pub fn a_complete_address_needs_a_path_test() {
  check([#("https://h.example", Accepted(True, False, False))])
}

/// Where a key may travel unencrypted. Generation leaves the decision to
/// HTTP Gun's destination policy, which sees the resolved address.
pub fn plaintext_hosts_differ_by_call_type_test() {
  let loopback = Accepted(True, True, False)
  let generation_only = Accepted(True, False, False)
  check([
    #("http://127.0.0.1:8080/v1", loopback),
    #("http://localhost:8080/v1", loopback),
    #("http://[::1]:8080/v1", loopback),
    #("HTTP://localhost:8080/v1", loopback),
    #("http://127.0.0.2:8080/v1", generation_only),
    #("http://10.0.0.1/v1", generation_only),
    #("http://h.example/v1", generation_only),
    #("http://localhost.h.example/v1", generation_only),
  ])
}

fn check(rows: List(#(String, Accepted))) -> Nil {
  use #(address, expected) <- list.each(rows)
  let found =
    Accepted(
      generation: accepted(generation(address)),
      classification: accepted(classification(address)),
      transcription: accepted(transcription(address)),
    )
  assert #(address, found) == #(address, expected)
}

fn accepted(prepared: Result(a, error.PrepareError)) -> Bool {
  case prepared {
    Ok(_) -> True
    Error(problem) -> {
      let assert error.InvalidSetting(error.Endpoint, _) = problem
      False
    }
  }
}

fn generation(address: String) {
  openai.new("k")
  |> openai.config
  |> llm_wire.with_endpoint(address)
  |> llm_wire.prepare(llm_wire.request("m", [message.User("hi")]))
}

fn classification(address: String) {
  classify.prepare(
    classify.typesafe(),
    classify.config(fn() { "k" }) |> classify.with_endpoint(address),
    classify.request(
      "m",
      value.String("s"),
      question.ask("c", question.noul(value.String("q"), None)),
    ),
  )
}

fn transcription(address: String) {
  let assert Ok(audio) = transcribe.audio(<<1>>, "audio/wav", 10)
  transcribe.google("k")
  |> transcribe.with_endpoint(address)
  |> transcribe.prepare(transcribe.settings("m"), audio)
}
