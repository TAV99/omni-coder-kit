//! Compare actual JSON-RPC frames. Only synthetic inputs are permitted here.
use super::*;
use std::collections::BTreeMap;

#[derive(Default)]
struct Capture {
    frames: Vec<Value>,
    digests: BTreeMap<String, String>,
}

impl Capture {
    fn call(&mut self, f: &Fixture, name: &str, method: &str, params: Value) -> Value {
        let request =
            json!({"jsonrpc":"2.0","id":self.frames.len()+1,"method":method,"params":params});
        let response = frame(f, &request);
        let failed = name.starts_with("reject-");
        assert_eq!(
            response.get("error").is_some(),
            failed,
            "{name}: {}",
            response["error"]
        );
        assert_eq!(response.get("result").is_some(), !failed);
        self.frames
            .push(json!({"case":name,"request":request,"response":response}));
        response["result"].clone()
    }

    fn normalize(&mut self, field: &str, value: &mut Value, project: &Value) {
        if value == project {
            *value = json!("/fixture/project");
        } else if field == "at" && value.is_number() {
            *value = json!(1700000000);
        } else if field == "digest" && value.is_string() {
            let digest = value.as_str().unwrap();
            assert_eq!(digest.len(), 64);
            assert!(digest.bytes().all(|b| b.is_ascii_hexdigit()));
            let next = self.digests.len() + 1;
            *value = json!(
                self.digests
                    .entry(digest.to_owned())
                    .or_insert_with(|| format!("{next:064x}"))
            );
        } else {
            match value {
                Value::Array(a) => {
                    for v in a {
                        self.normalize("", v, project)
                    }
                }
                Value::Object(o) => {
                    for (k, v) in o {
                        self.normalize(k, v, project)
                    }
                }
                _ => {}
            }
        }
    }

    fn verify(&mut self, f: &Fixture, group: &str) {
        let mut rows = Value::Array(std::mem::take(&mut self.frames));
        self.normalize("", &mut rows, &json!(f.home.join("project")));
        let text = serde_json::to_string_pretty(&rows).unwrap() + "\n";
        for private in [
            f.home.to_str().unwrap(),
            "PRIVATE_FIXTURE_MARKER",
            "key_digest",
            "input_digest",
            "module.exports",
        ] {
            assert!(
                !text.contains(private),
                "unexpected private fixture material"
            );
        }
        let file = format!("{group}.json");
        if std::env::var("OMNI_CAPTURE_LEAD").as_deref() == Ok("1") {
            fs::create_dir_all("target/lead-contracts").unwrap();
            fs::write(format!("target/lead-contracts/{file}"), &text).unwrap();
        } else {
            let saved = fs::read_to_string(format!("tests/lead/{file}")).unwrap();
            let expected: Value = serde_json::from_str(&saved).unwrap();
            let expected = expected.as_array().unwrap();
            let rows = rows.as_array().unwrap();
            assert_eq!(rows.len(), expected.len(), "{file}");
            for (actual, want) in rows.iter().zip(expected) {
                assert_eq!(actual, want, "{file} case {}", want["case"]);
            }
        }
    }
}

#[test]
fn lead_wire_contracts() {
    let mut f = Fixture::new();
    f.launch().unwrap();
    let mut c = Capture::default();
    let project = f.home.join("project");
    let t = c.call(
        &f,
        "open",
        "v1.discovery_open",
        json!({"project":project,"provider":"codex","key":"open"}),
    )["thread"]
        .as_i64()
        .unwrap();
    let page = json!({"thread":t,"limit":1});
    c.call(&f, "empty", "v1.discovery_read", page.clone());
    let ask = json!({"thread":t,"version":0,"key":"ask","text":"ask-choices"});
    c.call(&f, "send", "v1.discovery_send", ask.clone());
    settled(&f, t);
    c.call(&f, "receipt", "v1.discovery_send", ask);
    c.call(&f, "questions", "v1.discovery_read", page.clone());
    c.call(&f,"reject-duplicate-choice","v1.discovery_send",json!({"thread":t,"version":1,"key":"bad","answers":[{"id":"methods","selected":["email","email"]}]}));
    c.call(&f,"answer","v1.discovery_send",json!({"thread":t,"version":1,"key":"answer","answers":[{"id":"methods","selected":["apple","email"]}]}));
    settled(&f, t);
    c.call(&f, "answered", "v1.discovery_read", page.clone());
    c.call(
        &f,
        "history",
        "v1.discovery_list",
        json!({"project":project}),
    );
    let slow = c.call(
        &f,
        "open-slow",
        "v1.discovery_open",
        json!({"project":project,"provider":"codex","key":"cancel-thread"}),
    )["thread"]
        .as_i64()
        .unwrap();
    c.call(
        &f,
        "slow",
        "v1.discovery_send",
        json!({"thread":slow,"version":0,"key":"slow","text":"slow-discovery"}),
    );
    c.call(&f, "pending", "v1.discovery_read", json!({"thread":slow}));
    c.call(
        &f,
        "reject-stale-cancel",
        "v1.discovery_cancel",
        json!({"thread":slow,"version":0}),
    );
    c.call(
        &f,
        "cancel",
        "v1.discovery_cancel",
        json!({"thread":slow,"version":1}),
    );
    settled(&f, slow);
    c.call(&f, "cancelled", "v1.discovery_read", json!({"thread":slow}));
    let retry = json!({"thread":slow,"version":1,"key":"interrupted","text":"slow-discovery"});
    c.call(&f, "second-send", "v1.discovery_send", retry.clone());
    f.interrupt();
    f.launch().unwrap();
    let latest = json!({"thread":slow,"limit":1});
    let interrupted = c.call(&f, "interrupted", "v1.discovery_read", latest.clone());
    assert_eq!(interrupted["entries"][0]["state"], "interrupted");
    c.call(&f, "replay-interrupted", "v1.discovery_send", retry);
    c.call(
        &f,
        "bad-output",
        "v1.discovery_send",
        json!({"thread":slow,"version":2,"key":"invalid","text":"inject-grant"}),
    );
    settled(&f, slow);
    let failed = c.call(&f, "failed", "v1.discovery_read", latest);
    assert_eq!(failed["entries"][0]["state"], "failed");
    c.verify(&f, "discovery");

    f.rpc("save_team", json!({"name":"Pool","team":f.team}));
    c.call(
        &f,
        "propose",
        "v1.design_propose",
        json!({"thread":t,"version":2,"key":"design"}),
    );
    settled(&f, t);
    let first = c.call(&f, "draft", "v1.discovery_read", page.clone());
    c.call(&f,"edit","v1.design_edit",json!({"thread":t,"version":3,"key":"edit","design":{"goal":"Sum","approach":"Two modules","acceptance":"Sum is three"}}));
    let edited = c.call(&f, "edited", "v1.discovery_read", page.clone());
    c.call(&f,"reject-old-design","v1.design_decide",json!({"thread":t,"version":4,"key":"old","digest":first["design"]["digest"],"decision":"approve"}));
    c.call(&f,"approve","v1.design_decide",json!({"thread":t,"version":4,"key":"accept","digest":edited["design"]["digest"],"decision":"approve"}));
    c.call(&f,"select","v1.team_propose",json!({"thread":t,"version":5,"key":"select","preset":"Pool","test":"test.js","workers":["Backend","Frontend"]}));
    let selected = c.call(&f, "selected", "v1.discovery_read", page.clone());
    c.call(
        &f,
        "profiles",
        "v1.provider_registry",
        json!({"thread":t,"preset":"Pool"}),
    );
    c.call(&f,"route","v1.team_route",json!({"thread":t,"version":6,"key":"route","preset":"Pool","test":"test.js","worker_questions":true,"execution_policy":{"max_parallel":2,"worker_context":"task"},"routing":[{"specialty":"API","prefer":["Backend"]},{"specialty":"Web","prefer":["Frontend"]}]}));
    let routed = c.call(&f, "review", "v1.discovery_read", page);
    c.call(
        &f,
        "reject-old-preview",
        "v1.design_start_plan",
        json!({"thread":t,"version":7,"key":"stale","digest":selected["assembly"]["digest"]}),
    );
    let start = json!({"thread":t,"version":7,"key":"plan","digest":routed["assembly"]["digest"]});
    let id = c.call(&f, "plan", "v1.design_start_plan", start.clone())["id"]
        .as_i64()
        .unwrap();
    f.gate(id, "plan");
    c.call(&f, "replay-plan", "v1.design_start_plan", start);
    f.cancel(id);
    c.verify(&f, "design-team");

    c.call(
        &f,
        "rename",
        "v1.thread_rename",
        json!({"thread":t,"version":8,"key":"rename","title":"Sum"}),
    );
    let fork = c.call(
        &f,
        "fork",
        "v1.thread_fork",
        json!({"thread":t,"version":9,"key":"fork","at_version":2,"title":"Alternative"}),
    );
    c.call(
        &f,
        "archive",
        "v1.thread_archive",
        json!({"thread":fork["child"],"version":0,"key":"archive","archived":true}),
    );
    c.call(
        &f,
        "feed",
        "v1.thread_timeline",
        json!({"thread":t,"through":4,"limit":2}),
    );
    c.call(
        &f,
        "next",
        "v1.thread_timeline",
        json!({"thread":t,"after":2,"through":4,"limit":2}),
    );
    c.call(
        &f,
        "reject-cursor",
        "v1.thread_timeline",
        json!({"thread":t,"after":5,"through":4}),
    );
    let mut job = f.job("human", "dialogue-human");
    job["worker_questions"] = json!(true);
    job["execution_policy"] = json!({"max_parallel":1});
    let id = f.start(job);
    f.approve(id);
    let s = f.wait("snapshot", json!({"id":id}), |s| {
        s["worker_questions"][0].is_object()
    });
    let g = &s["worker_questions"][0];
    c.call(
        &f,
        "question",
        "v1.worker_dialogue",
        json!({"id":id,"task_id":"a"}),
    );
    let mut answer = json!({"id":id,"task_id":"a","turn_id":g["turn_id"],"request_id":"expired","key":"answer","answers":[{"id":"method","selected":["one"]}]});
    c.call(&f, "reject-expired", "v1.worker_answer", answer.clone());
    answer["request_id"] = g["request_id"].clone();
    c.call(&f, "answer", "v1.worker_answer", answer.clone());
    c.call(&f, "receipt", "v1.worker_answer", answer);
    f.status(id, "awaiting_human");
    c.call(
        &f,
        "dialogue",
        "v1.worker_dialogue",
        json!({"id":id,"task_id":"a"}),
    );
    c.verify(&f, "continuity");
}
