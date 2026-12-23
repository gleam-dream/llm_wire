//// When two JSON values are the same, for every place in LLM Wire that asks.
////
//// JSON Blueprint defines it for numbers: `==` on two `number.Number` is true
//// exactly when they are the same number, so `1.0` is `1.00`. Blueprint 4.0.0
//// has no such function for a whole `Value`, and does not promise in which
//// order `value.parse` lists the members of an object. When Blueprint gets an
//// equality of `Value`, it replaces this module.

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
