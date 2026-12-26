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
        "question": {"type": "string"},
        "options": {"type": "array", "items": {"type": "string"}, "maxItems": MAX_OPTIONS},
        "multiple": {"type": "boolean", "description": "Allow selecting several options"}
    }, "required": ["question"], "additionalProperties": false});
    json!({"type": "object", "properties": {
        "question": {"type": "string"},
        "options": {"type": "array", "items": {"type": "string"}, "maxItems": MAX_OPTIONS},
        "questions": {
            "type": "array", "items": question, "minItems": 1, "maxItems": MAX_QUESTIONS,
            "description": "Several related questions in one card instead of question/options"
        }
    }})
}

#[derive(Deserialize)]
struct Args {
    question: Option<String>,
    #[serde(default)]
    options: Vec<String>,
    #[serde(default)]
    questions: Vec<Question>,
}

/// The request to show for validated tool arguments.
pub(crate) fn request(args: &Value) -> Result<RequestKind> {
    let a: Args = serde_json::from_value(args.clone()).map_err(|_| anyhow::anyhow!("invalid arguments"))?;
    let mut questions = match (a.question, a.questions.is_empty()) {
        (Some(_), false) => bail!("give either question/options or questions, not both"),
        (Some(question), true) => {
            vec![Question { question, options: a.options, multiple: false, other: true }]
        }
        (None, true) => bail!("give a question"),
        (None, false) => a.questions,
    };
    ensure!(questions.len() <= MAX_QUESTIONS, "give at most {MAX_QUESTIONS} questions");
    for q in &mut questions {
        ensure!(!q.question.trim().is_empty(), "every question needs text");
        ensure!(q.options.len() <= MAX_OPTIONS, "give at most {MAX_OPTIONS} options per question");
        q.other = true;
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
    fn every_question_takes_a_typed_answer() {
        for args in [
            json!({"question": "Tea?", "options": ["Tea", "Coffee"]}),
            json!({"question": "Name?"}),
            json!({"questions": [{"question": "Tea?", "options": ["Tea", "Coffee"]}]}),
            json!({"questions": [{"question": "Tea?", "options": ["Tea", "Coffee"], "other": false}]}),
            json!({"questions": [{"question": "Which?", "options": ["A"], "multiple": true}, {"question": "Name?"}]}),
        ] {
            let RequestKind::Questions { questions } = request(&args).unwrap() else { panic!("{args}") };
            assert!(questions.iter().all(|q| q.other), "{args}");
        }
        assert!(!schema().to_string().contains("\"other\""), "the agent cannot turn it off");
    }

    #[test]
    fn invalid_requests_are_refused_before_showing() {
        for args in [
            json!({"question": "Tea?", "options": ["Tea", "Coffee"], "questions": [{"question": "x"}]}),
            json!({"question": " "}),
            json!({"questions": [{"question": " "}]}),
            json!({"question": "Many?", "options": vec!["x"; MAX_OPTIONS + 1]}),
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
