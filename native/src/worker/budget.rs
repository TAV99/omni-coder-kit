//! Compact verified worker history only. A provider never selects the budget or grants.
use crate::provider::cli_input;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct OmittedRange {
    operation: usize,
    offset: u64,
    bytes: usize,
}

// Only numeric accounting crosses the journal boundary. Ordinals start at one.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Compaction {
    pub original_input_bytes: usize,
    original_serialized_bytes: usize,
    omitted_operations: Vec<usize>,
    omitted_ranges: Vec<OmittedRange>,
}

/// The first manifest, the latest result and the latest read of each file
/// stay intact. Earlier results may be fetched again using their original
/// snapshot-bound request. Rereads count against the same dispatch limit.
pub(super) fn compose(
    provider: &str,
    mandatory: &str,
    history: &[Value],
    limit: usize,
) -> (String, Option<Compaction>) {
    // Serialize each verified result once, even if multiple omissions are needed.
    let mut items: Vec<_> = history.iter().map(Value::to_string).collect();
    let render = |items: &[String]| format!("{mandatory}\nOperations: [{}]", items.join(","));
    let mut text = render(&items);
    let original_serialized_bytes = cli_input(provider, &text).len();
    if text.len().max(original_serialized_bytes) <= limit {
        return (text, None);
    }
    let mut stats = Compaction {
        original_input_bytes: text.len(),
        original_serialized_bytes,
        omitted_operations: vec![],
        omitted_ranges: vec![],
    };
    // There are at most seven earlier calls. Re-encode after every omission
    // so nested escaping and UTF-8 use the same boundary as the actual CLI.
    for i in 1..history.len().saturating_sub(1) {
        let item = &history[i];
        let request = &item["request"];
        let result = &item["result"];
        if request["op"] == "read" {
            let newer = history[i + 1..].iter().any(|later| {
                later["request"]["op"] == "read" && later["request"]["path"] == request["path"]
            });
            if !newer {
                continue;
            }
            items[i] = json!({"reread":request,"sha256":result["sha256"]}).to_string();
            stats.omitted_ranges.push(OmittedRange {
                operation: i + 1,
                offset: result["offset"].as_u64().expect("verified read offset"),
                bytes: result["text"].as_str().expect("verified read text").len(),
            });
        } else if matches!(
            request["op"].as_str(),
            Some("list" | "search" | "symbol" | "references")
        ) {
            items[i] = json!({"repeat":request}).to_string();
        } else {
            // Future operations may carry decisions. Preserve them by default.
            continue;
        }
        stats.omitted_operations.push(i + 1);
        text = render(&items);
        if text.len() <= limit && cli_input(provider, &text).len() <= limit {
            break;
        }
    }
    // The meter records and refuses even the smallest prompt if still too
    // large. Never trim required instructions, decisions, grants or anchors.
    let compacted = !stats.omitted_operations.is_empty();
    (text, compacted.then_some(stats))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{interaction::Interaction, memory::CEILING, usage::Meter};

    fn read(path: &str, text: &str) -> Value {
        json!({"request":{"op":"read","snapshot":"session","path":path,"offset":0,"bytes":4096},
            "result":{"path":path,"sha256":"file","snapshot":"session","offset":0,"text":text}})
    }

    #[test]
    fn worker_budget_exact_limits_include_the_serialized_cli() {
        let history = [json!({"request":{"op":"list"},"result":{"snapshot":"session","files":[]}})];
        for provider in ["agy", "codex", "claude"] {
            let mut agent = crate::default_team()[1].clone();
            agent.provider = provider.to_owned();
            for limit in [1024, 8192, CEILING] {
                let mut ui = Interaction::default();
                let mut policy = json!({"worker_context":"task","workspace":"isolated",
                    "worker_tools":{"max_calls":4,"timeout_seconds":10,"versions":{(provider):"offline 1.0"}}});
                if limit != CEILING {
                    policy["max_worker_bytes"] = json!(limit);
                }
                ui.execution_policy = Some(serde_json::from_value(policy).unwrap());
                let meter = Meter {
                    ui: Some(&ui),
                    phase: "cook",
                    emit: &|_, _, _, _| {},
                    dispatch: None,
                };
                assert_eq!(meter.worker_limit(), Some(limit));
                let required = "goal ø雪 \\ \"\n";
                let (base, _) = compose(provider, required, &history, limit);
                let remaining = limit - cli_input(provider, &base).len();
                for size in [remaining - 1, remaining, remaining + 1] {
                    let header = format!("{required}{}", "a".repeat(size));
                    let (selected, report) = compose(provider, &header, &history, limit);
                    assert!(selected.starts_with(&header));
                    assert!(report.is_none());
                    assert_eq!(
                        meter.check_worker(&agent, &selected).is_ok(),
                        size <= remaining
                    );
                }
            }
        }
    }

    #[test]
    fn worker_budget_never_compacts_a_decision_manifest_or_latest_file_anchor() {
        let required = "Rules\nTask and goal\nApproval and permissions\nClarification data: keep the second option";
        let history = [
            json!({"request":{"op":"list"},"result":{"files":["a","b"],"snapshot":"session"}}),
            read("a", &"雪".repeat(700)),
            read("b", "anchor b"),
            json!({"request":{"op":"search","snapshot":"session","query":"hint"},"result":{"matches":[{"path":"a","offset":1}]}}),
            read("a", "anchor a"),
            json!({"request":{"op":"references","snapshot":"session","query":"latest"},"result":{"matches":[]}}),
        ];
        let (text, report) = compose("agy", required, &history, 1);
        assert_eq!(
            (text.clone(), report.clone()),
            compose("agy", required, &history, 1)
        );
        let changes = report.unwrap();
        assert_eq!(changes.omitted_operations, vec![2, 4]);
        assert_eq!(changes.omitted_ranges[0].bytes, 2100);
        let (header, body) = text.split_once("\nOperations: ").unwrap();
        assert_eq!(header, required);
        let ops: Value = serde_json::from_str(body).unwrap();
        for i in [0, 2, 4, 5] {
            assert_eq!(ops[i], history[i]);
        }
        assert_eq!(ops[1]["reread"], history[1]["request"]);
        assert_eq!(ops[1]["sha256"], "file");
        assert_eq!(ops[3]["repeat"], history[3]["request"]);
        assert!(cli_input("agy", &text).len() > 1);
        assert_eq!(history[1]["result"]["text"].as_str().unwrap().len(), 2100);
    }

    #[test]
    fn worker_budget_uses_the_actual_transport_and_evicts_oldest_first() {
        let history = [
            json!({"request":{"op":"list"}}),
            read("a", &"\"\\".repeat(400)),
            read("a", &"ä".repeat(600)),
            read("a", "target"),
        ];
        let (full, _) = compose("claude", "goal", &history, CEILING);
        let limit = full.len();
        assert!(compose("codex", "goal", &history, limit).1.is_none());
        let (small, report) = compose("agy", "goal", &history, limit);
        assert_eq!(report.unwrap().omitted_operations, vec![2]);
        assert!(cli_input("agy", &small).len() <= limit);
        assert_eq!(compose("claude", "goal", &history, limit), (full, None));
    }
}
