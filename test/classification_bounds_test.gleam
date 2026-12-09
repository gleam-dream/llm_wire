//// Numeric bounds and evidence-failure cases stated by the classification
//// design, exercised through the public question, prepare and receipt APIs.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit/should
import json/blueprint/codec
import json/blueprint/value
import llm_wire/classify
import llm_wire/classify/protocol
import llm_wire/classify/question
import llm_wire/error
import llm_wire/limit
import llm_wire/message

fn yes_batch(id: String) -> question.Batch(question.Noul) {
  question.ask(id, question.noul(value.String("Yes?"), None))
}

fn double(
  make: fn(String) -> question.Batch(a),
) -> fn(String) -> question.Batch(#(a, a)) {
  fn(prefix) { question.combine(make(prefix <> "a"), make(prefix <> "b")) }
}

pub fn a_batch_holds_at_most_256_questions_test() {
  let make_256 =
    yes_batch
    |> double
    |> double
    |> double
    |> double
    |> double
    |> double
    |> double
    |> double
  let full = make_256("q")
  list.length(question.definitions(full)) |> should.equal(256)
  let assert Error(problem) = question.check_combine(full, yes_batch("extra"))
  question.error_kind(problem) |> should.equal(question.InvalidDefinition)
}

fn alternatives(count: Int) -> List(question.Alternative(Int)) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, i) {
    question.alternative(int.to_string(i), i, value.Null)
  })
}

pub fn a_choice_has_2_through_255_alternatives_test() {
  list.each([0, 1, 256], fn(count) {
    let assert Error(problem) =
      question.check_choice(value.String("choose"), alternatives(count))
    question.error_kind(problem) |> should.equal(question.InvalidDefinition)
  })
  list.each([2, 255], fn(count) {
    question.check_choice(value.String("choose"), alternatives(count))
    |> should.be_ok
  })
}

pub fn a_score_has_2_through_10_levels_test() {
  list.each([2, 10], fn(count) {
    question.check_score(
      value.String("rate"),
      list.repeat(value.String("level"), count),
    )
    |> should.be_ok
  })
  list.each([1, 11], fn(count) {
    question.check_score(
      value.String("rate"),
      list.repeat(value.String("level"), count),
    )
    |> should.be_error
  })
}

pub fn ids_and_labels_are_trimmed_only_to_check_emptiness_test() {
  let yes = question.noul(value.String("Yes?"), None)
  question.check_ask("  ", yes) |> should.be_error
  question.check_choice(value.String("choose"), [
    question.alternative(" ", 1, value.Null),
    question.alternative("b", 2, value.Null),
  ])
  |> should.be_error
  let assert Ok(padded) = question.check_ask(" id ", yes)
  question.decode(padded, [#(" id ", protocol.Yes(0.5))]) |> should.be_ok
  question.decode(padded, [#("id", protocol.Yes(0.5))]) |> should.be_error
  let assert Ok(choice) =
    question.check_choice(value.String("choose"), [
      question.alternative(" a ", 1, value.Null),
      question.alternative("b", 2, value.Null),
    ])
  let assert Ok(choice) = question.check_ask("route", choice)
  let assert Ok(answer) =
    question.decode(choice, [
      #("route", protocol.Selected(" a ", [#(" a ", 0.75), #("b", 0.25)], None)),
    ])
  answer.label |> should.equal(" a ")
}

fn route() -> question.Batch(question.Choice(Int)) {
  question.ask(
    "route",
    question.choice(value.String("choose"), [
      question.alternative("a", 1, value.Null),
      question.alternative("b", 2, value.Null),
    ]),
  )
}

pub fn probabilities_sum_to_one_within_one_hundred_thousandth_test() {
  question.decode(route(), [
    #("route", protocol.Selected("b", [#("a", 0.5), #("b", 0.500009)], None)),
  ])
  |> should.be_ok
  question.decode(route(), [
    #("route", protocol.Selected("b", [#("a", 0.5), #("b", 0.50002)], None)),
  ])
  |> should.be_error
}

pub fn a_selected_choice_is_maximal_within_one_hundred_thousandth_test() {
  question.decode(route(), [
    #(
      "route",
      protocol.Selected("a", [#("a", 0.499996), #("b", 0.500004)], None),
    ),
  ])
  |> should.be_ok
  question.decode(route(), [
    #("route", protocol.Selected("a", [#("a", 0.49998), #("b", 0.50002)], None)),
  ])
  |> should.be_error
}

pub fn a_score_matches_its_distribution_within_level_scaled_tolerance_test() {
  let levels = [value.String("low"), value.String("high")]
  let rating =
    question.ask("score", question.score(value.String("rate"), levels))
  // Two levels allow 0.00002 between the position and the weighted mean 0.75.
  question.decode(rating, [
    #("score", protocol.Rated(0.750015, [#(0, 0.25), #(1, 0.75)], levels, None)),
  ])
  |> should.be_ok
  question.decode(rating, [
    #("score", protocol.Rated(0.75003, [#(0, 0.25), #(1, 0.75)], levels, None)),
  ])
  |> should.be_error
}

fn nested(depth: Int) -> String {
  string.repeat("[", depth) <> "0" <> string.repeat("]", depth)
}

pub fn shared_parsing_keeps_the_default_nesting_depth_of_128_test() {
  let wire =
    classify.wire(
      message.Custom("extension"),
      "https://extension.example/classify",
      fn(_, _, _) { Ok("{}") },
      fn(_) {
        Ok(classify.decoded("extension", [#("yes", protocol.Yes(0.9))], None))
      },
    )
  let receipt = classify.receipt_codec(wire, yes_batch("yes"))
  let saved = fn(response) {
    value.Array([
      value.String("llm.classification.receipt.v1"),
      value.String("model"),
      value.String("state"),
      value.String("{}"),
      value.String(response),
    ])
  }
  codec.decode(receipt, saved(nested(128))) |> should.be_ok
  codec.decode(receipt, saved(nested(129))) |> should.be_error
}

pub fn classification_endpoints_admit_https_or_loopback_http_with_a_path_test() {
  let prepare = fn(url) {
    classify.prepare(
      classify.typesafe(),
      classify.config(fn() { "key" }) |> classify.with_endpoint(url),
      classify.request("model", value.String("state"), yes_batch("yes")),
    )
  }
  list.each(
    [
      "https://example.com/v1",
      "http://127.0.0.1:8080/v1",
      "http://localhost/v1",
      "http://[::1]:8080/v1",
    ],
    fn(url) { prepare(url) |> should.be_ok },
  )
  list.each(
    [
      "https://example.com",
      "http://10.0.0.1/v1",
      "https://example.com/a\tb",
      "https://example.com/a\u{0}b",
      "https://example.com/a\u{7f}b",
    ],
    fn(url) {
      let assert Error(error.InvalidSetting(error.Endpoint, _)) = prepare(url)
    },
  )
}

pub fn nonpositive_live_limits_are_invalid_settings_before_credentials_test() {
  let revealed = process.new_subject()
  let settings =
    classify.config(fn() {
      process.send(revealed, Nil)
      "key"
    })
  let request =
    classify.request("model", value.String("state"), yes_batch("yes"))
  list.each(
    [
      #(settings |> classify.with_request_limit(0), limit.RequestBytes),
      #(settings |> classify.with_request_limit(-1), limit.RequestBytes),
      #(settings |> classify.with_response_limit(0), limit.ResponseBodyBytes),
    ],
    fn(entry) {
      let assert Error(error.InvalidSetting(error.LimitSetting(kind), _)) =
        classify.prepare(classify.typesafe(), entry.0, request)
      kind |> should.equal(entry.1)
      process.receive(revealed, 0) |> should.be_error
    },
  )
}

pub fn typesafe_state_is_text_an_object_or_an_array_test() {
  let prepare = fn(state) {
    classify.prepare(
      classify.typesafe(),
      classify.config(fn() { "key" }),
      classify.request("model", state, yes_batch("yes")),
    )
  }
  list.each([value.String("s"), value.Object([]), value.Array([])], fn(state) {
    prepare(state) |> should.be_ok
  })
  list.each([value.Null, value.Bool(True)], fn(state) {
    let assert Error(error.InvalidRequest(error.InvalidClassificationContent(_))) =
      prepare(state)
  })
}

/// A custom wire whose encoder accepts only the state it expects, so an
/// accepted state proves what the encoder received.
fn state_wire(expected: value.Value) -> classify.Wire {
  classify.wire(
    message.Custom("extension"),
    "https://extension.example/classify",
    fn(_, state, _) {
      case state == expected {
        True -> Ok("{}")
        False ->
          Error(
            error.InvalidRequest(error.InvalidClassificationContent(
              "the encoder received a different state",
            )),
          )
      }
    },
    fn(_) {
      Ok(classify.decoded("extension", [#("yes", protocol.Yes(0.9))], None))
    },
  )
}

pub fn every_wire_receives_only_text_object_or_array_state_test() {
  let prepare = fn(state) {
    classify.prepare(
      state_wire(state),
      classify.config(fn() { "key" }),
      classify.request("model", state, yes_batch("yes")),
    )
  }
  list.each(
    [value.Null, value.Bool(True), value.Number(number_one())],
    fn(state) {
      let assert Error(error.InvalidRequest(error.InvalidClassificationContent(
        _,
      ))) = prepare(state)
    },
  )
  list.each([value.String("s"), value.Object([]), value.Array([])], fn(state) {
    prepare(state) |> should.be_ok
  })
}

/// Admitted state passes through the shared JSON parse before a wire
/// encodes it, so a custom encoder receives the parsed form. Erlang's parse
/// does not keep this object's member order, so the encoder sees a state
/// different from the caller's.
pub fn every_wire_receives_state_normalised_by_the_shared_parse_test() {
  let state =
    value.Object([
      #("zeta", value.String("z")),
      #("alpha", value.Array([value.String("a")])),
    ])
  let assert Ok(parsed) =
    value.parse(value.to_string(state), value.default_limits())
  assert parsed != state
  let prepare = fn(expected) {
    classify.prepare(
      state_wire(expected),
      classify.config(fn() { "key" }),
      classify.request("model", state, yes_batch("yes")),
    )
  }
  prepare(parsed) |> should.be_ok
  let assert Error(error.InvalidRequest(error.InvalidClassificationContent(_))) =
    prepare(state)
}

pub fn receipts_with_scalar_state_are_refused_for_every_wire_test() {
  let receipt = fn(state) {
    classify.receipt_codec(state_wire(state), yes_batch("yes"))
  }
  let saved = fn(state) {
    value.Array([
      value.String("llm.classification.receipt.v1"),
      value.String("model"),
      state,
      value.String("{}"),
      value.String("{}"),
    ])
  }
  list.each(
    [value.Null, value.Bool(False), value.Number(number_one())],
    fn(state) { codec.decode(receipt(state), saved(state)) |> should.be_error },
  )
  list.each([value.String("s"), value.Object([]), value.Array([])], fn(state) {
    let restored = codec.decode(receipt(state), saved(state)) |> should.be_ok
    restored.state |> should.equal(state)
  })
}

fn number_one() {
  let assert Ok(value.Number(n)) = value.parse("1", value.default_limits())
  n
}
