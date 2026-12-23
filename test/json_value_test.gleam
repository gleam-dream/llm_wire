import json/blueprint/value
import llm_wire/internal/json_value

pub fn the_order_of_members_does_not_make_another_value_test() -> Nil {
  let member = fn(name, inner) { #(name, value.Object(inner)) }
  let x = #("x", value.Bool(True))
  let y = #("y", value.Null)
  let one = value.Array([value.Object([member("a", [x, y]), member("b", [])])])
  let other =
    value.Array([value.Object([member("b", []), member("a", [y, x])])])
  assert json_value.canonical(one) == json_value.canonical(other)
}

pub fn the_order_of_items_makes_another_value_test() -> Nil {
  let one = value.Array([value.Null, value.Bool(True)])
  let other = value.Array([value.Bool(True), value.Null])
  assert json_value.canonical(one) != json_value.canonical(other)
}
