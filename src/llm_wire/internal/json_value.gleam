//// When two JSON values are the same, and when a text is a JSON object, for
//// every place in LLM Wire that asks.
////
//// JSON Blueprint defines when two numbers are the same: `==` on two
//// `number.Number` is true exactly then, so `1.0` is `1.00`. Blueprint 4.0.0
//// has no such function for a whole `Value`, and does not promise in which
//// order `value.parse` lists the members of an object. When Blueprint gets an
//// equality of `Value`, it replaces `canonical`.

import gleam/json
import gleam/list
import gleam/string
import json/blueprint/value.{type Value}

/// `raw` with the members of every object in one order. Two values are the
/// same exactly when their canonical forms are equal with `==`.
pub fn canonical(raw: Value) -> Value {
  case raw {
    value.Object(fields) ->
      value.Object(
        fields
        |> list.map(fn(field) { #(field.0, canonical(field.1)) })
        |> list.sort(fn(left, right) { string.compare(left.0, right.0) }),
      )
    value.Array(items) -> value.Array(list.map(items, canonical))
    other -> other
  }
}

/// `text` unchanged when it is a JSON object, and otherwise an object with
/// `text` as the string `name`. A provider that takes only an object then
/// still sees every text. Numbers are read exactly, so `{"x":1e400}` is an
/// object; one that repeats a name is no single value, so it is not.
pub fn object_text(text: String, or_as name: String) -> String {
  case value.parse(text, value.unlimited()) {
    Ok(value.Object(_)) -> text
    _ -> json.to_string(json.object([#(name, json.string(text))]))
  }
}
