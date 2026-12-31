//! `ask_user`: one or more questions, shown one at a time in a single card.
//!
//! Every question also takes a typed answer. The agent has no say in that, so
//! the user is never limited to the options it thought of.

use anyhow::{Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use unum_proto::client::{Question, QuestionAnswer, RequestKind};

use crate::chat::Answer;

pub(crate) const MAX_QUESTIONS: usize = 6;
pub(crate) const MAX_OPTIONS: usize = 8;
const MAX_TEXT: usize = 2000;

pub(crate) fn schema() -> Value {
    let question = json!({"type": "object", "properties": {
        "question": {"type": "string", "minLength": 1},
        "type": {"type": "string", "enum": ["text", "single", "multiple"],
            "description": "text for free input, single for one choice, multiple whenever several selections are allowed"},
        "options": {"type": "array", "items": {"type": "string", "minLength": 1},
            "minItems": 1, "maxItems": MAX_OPTIONS,
            "description": "Required for single and multiple; omit for text"}
    }, "required": ["question", "type"], "additionalProperties": false});
    json!({"type": "object", "properties": {
        "questions": {"type": "array", "items": question, "minItems": 1, "maxItems": MAX_QUESTIONS}
    }, "required": ["questions"], "additionalProperties": false})
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Args {
    questions: Vec<Input>,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", deny_unknown_fields)]
enum Input {
    Text { question: String },
    Single { question: String, options: Vec<String> },
    Multiple { question: String, options: Vec<String> },
}

/// Only the model-facing input changes; persisted cards keep their wire format.
pub(crate) fn request(args: &Value) -> Result<RequestKind> {
    let args: Args = serde_json::from_value(args.clone())
        .map_err(|e| anyhow::anyhow!("expected questions array with type text, single or multiple: {e}"))?;
    ensure!((1..=MAX_QUESTIONS).contains(&args.questions.len()), "give 1 to {MAX_QUESTIONS} questions");
    let mut questions = Vec::with_capacity(args.questions.len());
    for input in args.questions {
        let (question, choices, multiple) = match input {
            Input::Text { question } => (question, None, false),
            Input::Single { question, options } => (question, Some(options), false),
            Input::Multiple { question, options } => (question, Some(options), true),
        };
        ensure!(!question.trim().is_empty(), "every question needs text");
        if let Some(options) = &choices {
            ensure!(
                (1..=MAX_OPTIONS).contains(&options.len()),
                "give 1 to {MAX_OPTIONS} options per choice question"
            );
            ensure!(options.iter().all(|s| !s.trim().is_empty()), "every option needs text");
        }
        questions.push(Question { question, options: choices.unwrap_or_default(), multiple, other: true });
    }
    Ok(RequestKind::Questions { questions })
}

/// Validates answers against the questions; extra answers are an error.
pub(crate) fn check(questions: &[Question], answers: Vec<QuestionAnswer>) -> Result<Vec<QuestionAnswer>> {
    ensure!(answers.len() == questions.len(), "answer every question (an empty answer skips it)");
    questions
        .iter()
        .zip(answers)
        .map(|(q, mut a)| {
            a.selected.sort_unstable();
            a.selected.dedup();
            ensure!(a.selected.iter().all(|&i| i < q.options.len()), "this answer does not fit the request");
            ensure!(q.multiple || a.selected.len() <= 1, "pick one option for \"{}\"", q.question);
            a.other = a.other.map(|t| t.trim().to_owned()).filter(|t| !t.is_empty());
            if let Some(text) = &a.other {
                ensure!(q.other, "\"{}\" takes no typed answer", q.question);
                ensure!(text.chars().count() <= MAX_TEXT, "the typed answer is too long");
                ensure!(q.multiple || a.selected.is_empty(), "pick one option or type an answer");
            }
            Ok(a)
        })
        .collect()
}

/// The tool result the model reads.
pub(crate) fn result(request: &RequestKind, answer: Option<Answer>) -> Result<String> {
    match (request, answer) {
        (_, None) => bail!("cancelled"),
        (RequestKind::Choice { options, .. }, Some(Answer::Chosen(i))) => {
            Ok(format!("The user chose: {}", options[i]))
        }
        (RequestKind::Questions { questions }, Some(Answer::Answers(answers))) => {
            let lines: Vec<Value> = questions
                .iter()
                .zip(&answers)
                .map(|(q, a)| {
                    let mut chosen: Vec<&str> = a.selected.iter().map(|&i| q.options[i].as_str()).collect();
                    if let Some(text) = &a.other {
                        chosen.push(text);
                    }
                    if chosen.is_empty() {
                        json!({"question": q.question, "skipped": true})
                    } else {
                        json!({"question": q.question, "answer": chosen})
                    }
                })
                .collect();
            Ok(format!("The user answered: {}", Value::Array(lines)))
        }
        _ => Ok("The user dismissed the question without choosing.".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn q(text: &str, options: &[&str], multiple: bool, other: bool) -> Question {
        Question {
            question: text.into(),
            options: options.iter().map(|s| (*s).into()).collect(),
            multiple,
            other,
        }
    }

    #[test]
    fn schema_requires_a_single_array_and_explicit_types() {
        let schema = schema();
        assert_eq!(schema["required"], json!(["questions"]));
        assert_eq!(schema["properties"].as_object().unwrap().len(), 1);
        let item = &schema["properties"]["questions"]["items"];
        assert_eq!(item["required"], json!(["question", "type"]));
        assert_eq!(item["properties"]["type"]["enum"], json!(["text", "single", "multiple"]));
        assert_eq!(item["properties"].as_object().unwrap().len(), 3);
    }

    #[test]
    fn typed_questions_preserve_cards_and_free_input() {
        let RequestKind::Questions { questions } = request(&json!({"questions": [
            {"question":"Name?", "type":"text"},
            {"question":"One?", "type":"single", "options":["A","B"]},
            {"question":"Several?", "type":"multiple", "options":["A","B"]}
        ]}))
        .unwrap() else {
            panic!()
        };
        assert_eq!(
            questions,
            vec![
                q("Name?", &[], false, true),
                q("One?", &["A", "B"], false, true),
                q("Several?", &["A", "B"], true, true)
            ]
        );
    }

    #[test]
    fn one_question_can_collect_two_selections() {
        let card = request(
            &json!({"questions":[{"question":"Feeds?", "type":"multiple", "options":["Flutter","GitHub"]}]}),
        )
        .unwrap();
        let RequestKind::Questions { questions } = &card else { panic!() };
        let answers = check(questions, vec![QuestionAnswer { selected: vec![0, 1], other: None }]).unwrap();
        assert_eq!(
            result(&card, Some(Answer::Answers(answers))).unwrap(),
            r#"The user answered: [{"question":"Feeds?","answer":["Flutter","GitHub"]}]"#
        );
    }

    #[test]
    fn invalid_requests_are_refused_before_showing() {
        for args in [
            json!({"question":"Tea?", "options":["Tea"]}),
            json!({"question":"Old", "questions":[{"question":"X", "type":"text"}]}),
            json!({"questions":[]}),
            json!({"questions":vec![json!({"question":"X", "type":"text"}); MAX_QUESTIONS+1]}),
            json!({"questions":[{"question":"X", "options":["A"]}]}),
            json!({"questions":[{"question":"X", "type":"single", "multiple":true, "options":["A"]}]}),
            json!({"questions":[{"question":"X", "type":"unknown"}]}),
            json!({"questions":[{"question":" ", "type":"text"}]}),
            json!({"questions":[{"question":"X", "type":"text", "options":[]}]}),
            json!({"questions":[{"question":"X", "type":"single"}]}),
            json!({"questions":[{"question":"X", "type":"multiple", "options":[]}]}),
            json!({"questions":[{"question":"X", "type":"single", "options":[" "]}]}),
            json!({"questions":[{"question":"X", "type":"multiple", "options":vec!["x"; MAX_OPTIONS+1]}]}),
            json!({}),
        ] {
            assert!(request(&args).is_err(), "{args}");
        }
    }

    #[test]
    fn answers_must_fit_their_questions() {
        let qs = [q("One", &["a", "b"], false, false), q("Many", &["a", "b", "c"], true, true)];
        let ok = check(
            &qs,
            vec![
                QuestionAnswer { selected: vec![1], other: None },
                QuestionAnswer { selected: vec![2, 0, 2], other: Some("  d ".into()) },
            ],
        )
        .unwrap();
        assert_eq!(ok[1], QuestionAnswer { selected: vec![0, 2], other: Some("d".into()) });
        let skipped = check(
            &qs,
            vec![QuestionAnswer::default(), QuestionAnswer { selected: vec![], other: Some(" ".into()) }],
        )
        .unwrap();
        assert_eq!(skipped, vec![QuestionAnswer::default(), QuestionAnswer::default()]);
        for bad in [
            vec![QuestionAnswer::default()],
            vec![QuestionAnswer { selected: vec![0, 1], other: None }, QuestionAnswer::default()],
            vec![QuestionAnswer { selected: vec![2], other: None }, QuestionAnswer::default()],
            vec![QuestionAnswer { selected: vec![], other: Some("x".into()) }, QuestionAnswer::default()],
            vec![
                QuestionAnswer::default(),
                QuestionAnswer { selected: vec![], other: Some("x".repeat(MAX_TEXT + 1)) },
            ],
        ] {
            assert!(check(&qs, bad).is_err());
        }
    }

    #[test]
    fn the_model_reads_labels_and_skips() {
        let request = RequestKind::Questions {
            questions: vec![
                q("Kinds", &["Shopping", "News"], true, true),
                q("Delivery", &["Chat", "Email"], false, false),
            ],
        };
        let answers = vec![
            QuestionAnswer { selected: vec![1], other: Some("Bills".into()) },
            QuestionAnswer::default(),
        ];
        let text = result(&request, Some(Answer::Answers(answers))).unwrap();
        assert_eq!(
            text,
            r#"The user answered: [{"question":"Kinds","answer":["News","Bills"]},{"question":"Delivery","skipped":true}]"#
        );
        assert!(result(&request, None).is_err());
        assert!(result(&request, Some(Answer::Dismissed)).unwrap().contains("dismissed"));
    }
}
