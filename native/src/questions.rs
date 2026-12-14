//! Strict planning questions and normalized human answers.
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashSet;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Choice {
    id: String,
    label: String,
    #[serde(default)]
    recommended: bool,
}
#[derive(Deserialize, Serialize)]
#[serde(tag = "type", deny_unknown_fields)]
enum Question {
    #[serde(rename = "text")]
    Text {
        id: String,
        label: String,
        required: bool,
    },
    #[serde(rename = "single")]
    Single {
        id: String,
        label: String,
        required: bool,
        choices: Vec<Choice>,
        #[serde(default)]
        allow_other: bool,
    },
    #[serde(rename = "multiple")]
    Multiple {
        id: String,
        label: String,
        required: bool,
        choices: Vec<Choice>,
        #[serde(default)]
        allow_other: bool,
    },
}
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Group {
    questions: Vec<Question>,
}
#[derive(Deserialize, Serialize)]
#[serde(untagged)]
enum Answer {
    Text(TextAnswer),
    Select(SelectAnswer),
}
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct TextAnswer {
    id: String,
    text: String,
}
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct SelectAnswer {
    id: String,
    selected: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    other: Option<String>,
}
fn text(s: &str) -> Result<()> {
    ensure!(
        !s.trim().is_empty() && s.len() <= 2048 && !s.contains('\0'),
        "Invalid question text"
    );
    crate::context::check_text(s)
}
pub(crate) fn group(value: &Value) -> Result<Value> {
    ensure!(value.to_string().len() <= 16384, "Question group too large");
    let group: Group = serde_json::from_value(value.clone())?;
    ensure!(
        (1..=6).contains(&group.questions.len()),
        "Expected 1–6 questions"
    );
    let mut ids = HashSet::new();
    for q in &group.questions {
        let (id, label, choices) = match q {
            Question::Text { id, label, .. } => (id, label, None),
            Question::Single {
                id, label, choices, ..
            }
            | Question::Multiple {
                id, label, choices, ..
            } => (id, label, Some(choices)),
        };
        ensure!(crate::label(id) && ids.insert(id), "Invalid question ID");
        text(id)?;
        text(label)?;
        if let Some(choices) = choices {
            ensure!((2..=8).contains(&choices.len()), "Expected 2–8 choices");
            let mut opts = HashSet::new();
            ensure!(
                choices.iter().filter(|c| c.recommended).count() <= 1,
                "Multiple recommendations"
            );
            for c in choices {
                ensure!(
                    crate::label(&c.id) && opts.insert(&c.id),
                    "Invalid choice ID"
                );
                text(&c.id)?;
                text(&c.label)?;
            }
        }
    }
    Ok(serde_json::to_value(group)?)
}
pub(crate) fn validate(g: &Value, answers: &Value) -> Result<Value> {
    let g: Group = serde_json::from_value(group(g)?)?;
    ensure!(answers.to_string().len() <= 16384, "Answer group too large");
    let mut answers: Vec<Answer> = serde_json::from_value(answers.clone())?;
    let mut used = HashSet::new();
    let mut normalized = vec![];
    for q in g.questions {
        let (id, required) = match &q {
            Question::Text { id, required, .. }
            | Question::Single { id, required, .. }
            | Question::Multiple { id, required, .. } => (id, required),
        };
        let matches: Vec<_> = answers
            .iter()
            .enumerate()
            .filter(|(_, a)| match a {
                Answer::Text(a) => &a.id == id,
                Answer::Select(a) => &a.id == id,
            })
            .map(|(i, _)| i)
            .collect();
        ensure!(
            matches.len() <= 1 && (!required || !matches.is_empty()),
            "Missing or duplicate answer"
        );
        let Some(i) = matches.first() else { continue };
        used.insert(*i);
        match (&q, &mut answers[*i]) {
            (Question::Text { .. }, Answer::Text(a)) => text(&a.text)?,
            (
                Question::Single {
                    choices,
                    allow_other,
                    ..
                }
                | Question::Multiple {
                    choices,
                    allow_other,
                    ..
                },
                Answer::Select(a),
            ) => {
                let mut seen = HashSet::new();
                for s in &a.selected {
                    ensure!(
                        seen.insert(s.clone()) && choices.iter().any(|c| &c.id == s),
                        "Invalid selection"
                    );
                }
                if let Some(other) = &a.other {
                    ensure!(*allow_other, "Custom answer unavailable");
                    text(other)?;
                }
                let count = a.selected.len() + usize::from(a.other.is_some());
                ensure!(
                    count > 0 && (!matches!(q, Question::Single { .. }) || count == 1),
                    "Invalid selection count"
                );
                a.selected = choices
                    .iter()
                    .filter(|c| seen.contains(&c.id))
                    .map(|c| c.id.clone())
                    .collect();
            }
            _ => anyhow::bail!("Invalid answer shape"),
        }
        normalized.push(serde_json::to_value(&answers[*i])?);
    }
    ensure!(used.len() == answers.len(), "Unknown answer");
    Ok(json!(normalized))
}
pub(crate) fn rehearsal() -> Value {
    json!({"questions":[{"id":"methods","type":"multiple","label":"Sign-in methods?","required":true,"choices":[{"id":"email","label":"Email"},{"id":"apple","label":"Apple"}]},{"id":"deadline","type":"text","label":"Deadline?","required":false}]})
}
pub(crate) fn receipt(id: &Value, p: &Value, replayed: bool) -> Value {
    json!({"id":id,"question_id":p["question_id"],"version":p["version"],"accepted":true,"replayed":replayed})
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn p08_question_limits_and_normalization() {
        let g = json!({"questions":[{"id":"m","type":"multiple","label":"Chọn","required":true,"choices":[{"id":"a","label":"A","recommended":true},{"id":"b","label":"B"}]}]});
        assert_eq!(
            validate(&g, &json!([{"id":"m","selected":["b","a"]}])).unwrap(),
            json!([{"id":"m","selected":["a","b"]}])
        );
        for answers in [
            json!([{"id":"m","selected":["a","a"]}]),
            json!([{"id":"m","selected":[],"other":"x"}]),
            json!([{"id":"m","selected":["a"]},{"id":"m","selected":["b"]}]),
        ] {
            assert!(validate(&g, &answers).is_err());
        }
        let mut bad = g.clone();
        bad["assignments"] = json!([]);
        assert!(group(&bad).is_err());
        bad = g.clone();
        bad["questions"][0]["choices"][1]["recommended"] = json!(true);
        assert!(group(&bad).is_err());
        bad = g.clone();
        bad["questions"][0]["label"] = json!("password=private");
        assert!(group(&bad).is_err());
        bad = g.clone();
        bad["questions"][0]["extra"] = json!(true);
        assert!(group(&bad).is_err());
        bad["questions"] = json!([]);
        assert!(group(&bad).is_err());
    }

    #[test]
    fn p08_question_validation() {
        let group = json!({"questions":[{"id":"method","type":"single","label":"Choose","required":true,"choices":[{"id":"email","label":"Email"},{"id":"apple","label":"Apple"}],"allow_other":true},{"id":"note","type":"text","label":"Note","required":false}]});
        let valid = json!([{"id":"method","selected":["apple"]}]);
        assert!(validate(&group, &valid).is_ok());
        assert!(validate(&group, &json!([])).is_err());
        assert!(validate(&group, &json!([{"id":"method","selected":["unknown"]}])).is_err());
        assert!(
            validate(
                &group,
                &json!([{"id":"method","selected":["email"],"text":"x"}])
            )
            .is_err()
        );
        assert!(
            validate(
                &group,
                &json!([{"id":"method","selected":[],"other":"custom"}])
            )
            .is_ok()
        );
        let mut duplicate = group.clone();
        duplicate["questions"][0]["choices"][1]["id"] = json!("email");
        assert!(validate(&duplicate, &valid).is_err());
    }
}
