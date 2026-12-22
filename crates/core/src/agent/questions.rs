//! `ask_user`: one or more questions, shown one at a time in a single card.
//!
//! A single question with options only is still sent as the original
//! `Choice` request, so clients that predate `Questions` keep working.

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
        "multiple": {"type": "boolean", "description": "Allow selecting several options"},
        "other": {"type": "boolean", "description": "Let the user type their own answer"}
    }, "required": ["question"], "additionalProperties": false});
    json!({"type": "object", "properties": {
        "question": {"type": "string"},
        "options": {"type": "array", "items": {"type": "string"}, "minItems": 2, "maxItems": MAX_OPTIONS},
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
    let questions = match (a.question, a.questions.is_empty()) {
        (Some(_), false) => bail!("give either question/options or questions, not both"),
        (Some(question), true) => {
            ensure!(a.options.len() >= 2, "give at least two options");
            return Ok(RequestKind::Choice { question, options: a.options });
        }
        (None, true) => bail!("give a question"),
        (None, false) => a.questions,
    };
    ensure!(questions.len() <= MAX_QUESTIONS, "give at most {MAX_QUESTIONS} questions");
    for q in &questions {
        ensure!(!q.question.trim().is_empty(), "every question needs text");
        ensure!(q.options.len() <= MAX_OPTIONS, "give at most {MAX_OPTIONS} options per question");
        ensure!(
            q.other || q.options.len() >= 2 || (q.multiple && !q.options.is_empty()),
            "\"{}\" needs at least two options or other: true",
            q.question
        );
    }
    // One plain question: the original card, understood by every client.
    if let [q] = questions.as_slice()
        && !q.multiple
        && !q.other
    {
        return Ok(RequestKind::Choice { question: q.question.clone(), options: q.options.clone() });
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
    fn a_single_plain_question_stays_a_choice() {
        for args in [
            json!({"question": "Tea?", "options": ["Tea", "Coffee"]}),
            json!({"questions": [{"question": "Tea?", "options": ["Tea", "Coffee"]}]}),
        ] {
            assert!(
                matches!(request(&args).unwrap(), RequestKind::Choice { options, .. } if options.len() == 2)
            );
        }
        let multi = json!({"questions": [{"question": "Which?", "options": ["A", "B"], "multiple": true}]});
        assert!(matches!(request(&multi).unwrap(), RequestKind::Questions { .. }));
    }

    #[test]
    fn invalid_requests_are_refused_before_showing() {
        for args in [
            json!({"question": "Tea?", "options": ["Tea"]}),
            json!({"question": "Tea?", "options": ["Tea", "Coffee"], "questions": [{"question": "x", "other": true}]}),
            json!({"questions": [{"question": " ", "other": true}]}),
            json!({"questions": [{"question": "Only one", "options": ["A"]}]}),
            json!({}),
        ] {
            assert!(request(&args).is_err(), "{args}");
        }
        let free = json!({"questions": [{"question": "Name?", "other": true}]});
        assert!(matches!(request(&free).unwrap(), RequestKind::Questions { .. }));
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
