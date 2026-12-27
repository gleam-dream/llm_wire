//// The representation behind `llm_wire/classify/question.Question` and
//// `llm_wire/classify/question.Batch`.

import llm_wire/classify/protocol.{type Answer, type QuestionView}
import llm_wire/internal/classification/wire

pub opaque type Question(a) {
  Question(
    definition: QuestionView,
    decode: fn(Answer) -> Result(a, wire.Error),
  )
}

pub opaque type Batch(a) {
  Batch(
    definitions: List(#(String, QuestionView)),
    decode: fn(List(#(String, Answer))) -> Result(a, wire.Error),
  )
}

pub fn question(
  definition: QuestionView,
  decode: fn(Answer) -> Result(a, wire.Error),
) -> Question(a) {
  Question(definition:, decode:)
}

pub fn question_definition(question: Question(a)) -> QuestionView {
  question.definition
}

pub fn question_decode(
  question: Question(a),
) -> fn(Answer) -> Result(a, wire.Error) {
  question.decode
}

pub fn batch(
  definitions: List(#(String, QuestionView)),
  decode: fn(List(#(String, Answer))) -> Result(a, wire.Error),
) -> Batch(a) {
  Batch(definitions:, decode:)
}

pub fn definitions(batch: Batch(a)) -> List(#(String, QuestionView)) {
  batch.definitions
}

pub fn decode(
  batch: Batch(a),
) -> fn(List(#(String, Answer))) -> Result(a, wire.Error) {
  batch.decode
}
