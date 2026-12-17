//! Terminal client and entry point for the single-writer service.
use anyhow::{Context, Result, bail, ensure};
use omni_native::{
    Agent,
    client::{home, json_input, request},
    default_team,
    service::serve,
    validate_team,
};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::Write,
    os::unix::process::CommandExt,
    path::Path,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const HELP: &str = r#"Omni Core · native workspace service
  worker-preview PROJECT (--read PATH | --edit PATH)...   local JSON request on stdin
  serve                                      own the local socket in the foreground
  up | health | stop                         manage a background Core
  thread-timeline THREAD [AFTER [THROUGH]]     unified event references
  thread-search PROJECT QUERY [active|archived] [BEFORE]
  thread-rename THREAD VERSION KEY TITLE
  thread-archive THREAD VERSION KEY on|off
  thread-fork THREAD VERSION KEY AT_VERSION TITLE
  discovery-open PROJECT PROVIDER KEY [MODEL]  open a private Lead thread (no call)
  discovery-list PROJECT [BEFORE]              list threads for a project
  discovery-read THREAD [BEFORE [LIMIT]]       read current state and recent entries
  discovery-send THREAD VERSION KEY TEXT       send a message to the Lead CLI
  discovery-answer THREAD VERSION KEY FILE     answer questions with a JSON array
  discovery-cancel THREAD VERSION              stop this pending CLI turn
  design-propose THREAD VERSION KEY            ask for a shareable design
  design-edit THREAD VERSION KEY FILE          revise design locally and request review
  design-decide THREAD VERSION KEY DIGEST approve|reject
  provider-registry THREAD PRESET
  team-route THREAD VERSION KEY PRESET TEST ROUTING_JSON_FILE [--worker-questions] [--execution-policy FILE]
  team-propose THREAD VERSION KEY PRESET TEST [--worker-questions] [--execution-policy FILE] [WORKER ...]
  design-start-plan THREAD VERSION KEY DIGEST  start interactive planning only
  probe                                      check installed provider binaries
  providers [ID]                             CLI discovery and observed run outcomes
  extensions PROJECT [PRESET]                local inventory and skill diagnostics
  pin-skills PROJECT PRESET                  print a pinned team, no preset changes
  ship ID                                    inspect candidate selection and evidence
  github-tracking ID                         read local PR and release observations
  github-refresh ID pr|release               query the verified target with GitHub CLI
  github-status ID                           read local GitHub draft receipts
  github-check ID DIGEST OWNER/REPO pr BASE | release TAG
  github-draft ID DIGEST OWNER/REPO pr BASE | release TAG
  git-status ID                              check HEAD and local branch readiness
  git-commit ID DIGEST                       confirm one new local branch on a terminal
  ship-draft ID DIGEST                       preview PR and release notes locally
  select-patch ID DIGEST | reject-candidate ID DIGEST
  export-patch ID DIGEST FILE                save selected patch to a new file
  projects [BEFORE]                          projects by most recent run ID
  history [--project PATH] [--before ID]     runs by project and exclusive cursor
  snapshot ID                                run, graph, role routes and active gate
  timeline ID [AFTER [THROUGH]]              recovery and progress without raw source
  [interactive] --lead-notes FILE START...     opt into exact reviewed selections
  task-workspaces ID                          inspect staged task file statistics
  task-diff ID SEQ PATH                       show one task submission before merging
  execution-report ID                         read per-role and per-provider usage estimates
  context-budget ID                           latest Lead prompt size and omissions
  draft-summary ID KEY                        ask for an advisory draft in chat
  memory PROJECT [BEFORE [LIMIT]]             list reviewed notes, newest first
  save-note PROJECT KEY FILE                  save reviewed note JSON
  forget-note PROJECT ID VERSION KEY          delete an exact version
  template                                   print an editable default team
  save NAME FILE | teams | team NAME         store and inspect team presets
  rehearse PROJECT KEY GOAL [PRESET]         local simulation, no providers
  live PROJECT KEY GOAL PRESET [--allow-paid]
  develop PROJECT KEY GOAL PRESET TEST_FILE   CLI-only edits and isolated tests
  coordinate PROJECT KEY GOAL PRESET TEST_FILE   CLI-only task graph and merged tests
  graph ID                                    inspect revisions, executors and file conflicts
  recovery-status ID                         inspect an interrupted session locally
  recover ID KEY                             recover a frozen CLI session in a new run
  retry ID KEY [PRESET] [--share-handoff] [--allow-paid]
  run ID | handoff ID | pause ID | resume ID | cancel ID
  events ID [AFTER] | watch ID               read durable activity
  interactive [--manual-recovery] [--questions] [--worker-questions] [--execution-policy FILE] [--local-tools] [--structural-replans] START...   require approval for a new run or retry
  approve-plan ID VERSION | request-plan-change ID VERSION NOTE
  quota ID                                   inspect observed quota and waits
  quota-policy ID KEY MAX_WAIT_SECONDS        opt in, or use zero to disable
  reply-preview ID MESSAGE                   inspect transient Lead text
  steer ID KEY TASK TEXT                      request an instruction change
  decide-steering ID REQUEST VERSION accept|reject KEY
  agents ID [THROUGH]                        read delegated work and attempts
  propose-replan ID KEY TEXT | replan ID REQUEST
  decide-replan ID REQUEST VERSION accept|reject KEY
  tools ID | tool-request ID REQUEST
  decide-tool ID REQUEST VERSION allow_once|deny KEY
  worker-dialogue ID [TASK]
  worker-answer ID TASK TURN REQUEST KEY ANSWERS_JSON_FILE
  questions ID [THROUGH]                     read private clarification history
  answer-questions ID QUESTION VERSION KEY FILE
  chat ID KEY TEXT                           queue one Lead message, safe to replay
  conversation ID [BEFORE [THROUGH]]         read the latest Lead exchanges
  send-lead-message ID TEXT                  legacy inbox, no replay protection
  recovery-options ID TASK
  retry-task ID VERSION TASK WORKER | reassign-task ID VERSION TASK WORKER
  send-correction ID VERSION TASK NOTE FINDING [FINDING ...]
  pause-task | resume-task | stop-turn | cancel-task  ID TASK TURN_ID

START is rehearse, live, develop, coordinate or retry with its usual arguments.
Use snapshot ID for the current gate version, task and turn IDs.

Each KEY identifies one submission. Reuse it only for identical input.
Live calls send the goal, scoped inputs, selected skills and team handoffs to providers.
Use a new run for changed goals. Coordinate supports per-worker fallback_workers.
A same-team retry can reuse valid tasks from a partially completed graph.
Use changes ID to inspect and integrate ID for interactive local approval.
Only git-commit can create a local commit. GitHub check, refresh and draft use the network.
Only github-draft can send a draft after terminal confirmation. No push or release publication."#;

fn up(home: &Path) -> Result<Value> {
    if let Ok(info) = request(home, "health", json!({})) {
        return Ok(info);
    }
    let mut child = Command::new(env::current_exe()?)
        .arg("serve")
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        if let Ok(info) = request(home, "health", json!({})) {
            return Ok(info);
        }
        if child.try_wait()?.is_some() {
            break;
        }
        thread::sleep(Duration::from_millis(40));
    }
    bail!("Could not start Core. Use 'serve' for details")
}
fn watch(home: &Path, id: i64) -> Result<()> {
    let mut after = 0;
    loop {
        let run = request(home, "run", json!({"id":id}))?;
        loop {
            let events = request(home, "events", json!({"id":id,"after":after}))?;
            let page = events.as_array().context("Invalid event page")?;
            for event in page {
                after = event["seq"].as_i64().context("Invalid sequence")?;
                println!("{event}");
            }
            if page.len() < 8 {
                break;
            }
        }
        match run["status"].as_str() {
            Some("running" | "paused" | "cancelling") => thread::sleep(Duration::from_millis(250)),
            Some("awaiting_human" | "integrated") => return Ok(()),
            _ => bail!("Run {} ended with {}", id, run["status"]),
        }
    }
}
fn policy_file(file: &str) -> Result<Value> {
    let policy = json_input(Path::new(file))?;
    ensure!(policy.is_object(), "Expected an execution policy object");
    Ok(policy)
}

fn main() -> Result<()> {
    let mut args: Vec<String> = env::args().skip(1).collect();
    if args.first().is_some_and(|s| s == "__provider_owner") {
        let status = omni_native::provider_owner(&args[1..])?;
        std::process::exit(status);
    }
    let interactive = args.first().is_some_and(|s| s == "interactive");
    let mut notes = None;
    let mut manual = false;
    let mut questions = false;
    let mut worker_questions = false;
    let mut execution_policy = None;
    let mut tools = false;
    let mut structural = false;
    if interactive {
        args.remove(0);
    }
    if interactive || args.first().is_some_and(|s| s == "--lead-notes") {
        while args.first().is_some_and(|s| {
            matches!(
                s.as_str(),
                "--manual-recovery"
                    | "--worker-questions"
                    | "--execution-policy"
                    | "--questions"
                    | "--local-tools"
                    | "--structural-replans"
                    | "--lead-notes"
            )
        }) {
            if args[0] == "--lead-notes" {
                ensure!(
                    notes.is_none() && args.len() > 1,
                    "Expected one selection file"
                );
                notes = Some(json_input(Path::new(&args[1]))?);
                args.drain(..2);
                continue;
            }
            ensure!(interactive, "Expected an interactive start");
            if args[0] == "--structural-replans" {
                args.remove(0);
                structural = true;
                continue;
            }
            if args[0] == "--local-tools" {
                args.remove(0);
                tools = true;
                continue;
            }
            if args[0] == "--execution-policy" {
                ensure!(
                    execution_policy.is_none() && args.len() > 1,
                    "Expected one execution policy file"
                );
                execution_policy = Some(policy_file(&args[1])?);
                args.drain(..2);
                continue;
            }
            if args[0] == "--worker-questions" {
                args.remove(0);
                worker_questions = true;
                continue;
            }
            if args[0] == "--questions" {
                args.remove(0);
                questions = true;
                continue;
            }
            args.remove(0);
            manual = true;
        }
        ensure!(
            args.first().is_some_and(|s| matches!(
                s.as_str(),
                "rehearse" | "live" | "develop" | "coordinate" | "retry"
            )),
            "Expected a start command"
        );
    }
    let command = args.first().map(String::as_str).unwrap_or("help");
    if command == "worker-preview" {
        let root = args.get(1).context("Expected a project path")?;
        let response =
            omni_native::worker_preview(Path::new(root), &args[2..], std::io::stdin().lock())?;
        println!("{response}");
        return Ok(());
    }
    let h = home()?;
    let call = |method: &str, mut params: Value| {
        if method == "start"
            && let Some(selections) = &notes
        {
            params["lead_notes"] = selections.clone();
        }
        if method == "start" && interactive {
            params["interactive_questions"] = json!(questions);
            if let Some(policy) = &execution_policy {
                params["execution_policy"] = policy.clone();
            }
            if worker_questions {
                params["worker_questions"] = json!(true);
            }
            if structural {
                params["structural_replans"] = json!(true);
            }
            if tools {
                params["local_tools"] = json!(true);
            }
            params["interactive"] = json!(true);
            params["manual_recovery"] = json!(manual);
        }
        request(&h, method, params)
    };
    let arg = |i: usize| {
        args.get(i)
            .context("Missing argument. See omni-core --help")
    };
    let number = |i| -> Result<i64> { Ok(arg(i)?.parse::<i64>()?) };
    let team = |name: &str| call("team", json!({"name":name}));
    let data = match command {
        "help" | "--help" | "-h" => {
            println!("{HELP}");
            return Ok(());
        }
        "serve" if args.len() == 1 => return serve(&h),
        "up" if args.len() == 1 => up(&h)?,
        "thread-timeline" if (2..=4).contains(&args.len()) => {
            let mut p = json!({"thread":number(1)?});
            if args.len() > 2 {
                p["after"] = json!(number(2)?);
            }
            if args.len() > 3 {
                p["through"] = json!(number(3)?);
            }
            call("thread_timeline", p)?
        }
        "thread-search" if (3..=5).contains(&args.len()) => {
            let archived = match args.get(3).map(String::as_str) {
                None | Some("active") => false,
                Some("archived") => true,
                _ => bail!("Expected active or archived"),
            };
            let mut p =
                json!({"project":fs::canonicalize(arg(1)?)?,"query":arg(2)?,"archived":archived});
            if args.len() == 5 {
                p["before"] = json!(number(4)?);
            }
            call("discovery_list", p)?
        }
        "discovery-open" if (4..=5).contains(&args.len()) => call(
            "discovery_open",
            json!({"project":fs::canonicalize(arg(1)?)?,"provider":arg(2)?,"key":arg(3)?,"model":args.get(4).map_or("",String::as_str)}),
        )?,
        "discovery-list" if (2..=3).contains(&args.len()) => {
            let mut p = json!({"project":fs::canonicalize(arg(1)?)?});
            if args.len() == 3 {
                p["before"] = json!(number(2)?);
            }
            call("discovery_list", p)?
        }
        "discovery-read" if (2..=4).contains(&args.len()) => {
            let mut p = json!({"thread":number(1)?});
            if args.len() > 2 {
                p["before"] = json!(number(2)?);
            }
            if args.len() > 3 {
                p["limit"] = json!(number(3)?);
            }
            call("discovery_read", p)?
        }
        "provider-registry" if args.len() == 3 => call(
            "provider_registry",
            json!({"thread":number(1)?,"preset":arg(2)?}),
        )?,
        "discovery-cancel" if args.len() == 3 => call(
            "discovery_cancel",
            json!({"thread":number(1)?,"version":number(2)?}),
        )?,
        "thread-rename" | "thread-archive" | "thread-fork" | "discovery-send"
        | "discovery-answer" | "design-propose" | "design-edit" | "design-decide"
        | "team-route" | "team-propose" | "design-start-plan" => {
            let mut p = json!({"thread":number(1)?,"version":number(2)?,"key":arg(3)?});
            let method = match (command, args.len()) {
                ("thread-rename", 5) => {
                    p["title"] = json!(arg(4)?);
                    "thread_rename"
                }
                ("thread-archive", 5) => {
                    p["archived"] = json!(match arg(4)?.as_str() {
                        "on" => true,
                        "off" => false,
                        _ => bail!("Expected on or off"),
                    });
                    "thread_archive"
                }
                ("thread-fork", 6) => {
                    p["at_version"] = json!(number(4)?);
                    p["title"] = json!(arg(5)?);
                    "thread_fork"
                }
                ("discovery-send", 5) => {
                    p["text"] = json!(arg(4)?);
                    "discovery_send"
                }
                ("discovery-answer", 5) => {
                    p["answers"] = json_input(Path::new(arg(4)?))?;
                    "discovery_send"
                }
                ("design-edit", 5) => {
                    p["design"] = json_input(Path::new(arg(4)?))?;
                    "design_edit"
                }
                ("design-propose", 4) => "design_propose",
                ("design-decide", 6) => {
                    p["digest"] = json!(arg(4)?);
                    p["decision"] = json!(arg(5)?);
                    "design_decide"
                }
                ("team-route", 7..) | ("team-propose", 6..) => {
                    p["preset"] = json!(arg(4)?);
                    p["test"] = json!(arg(5)?);
                    let route = command == "team-route";
                    let mut index = if route { 7 } else { 6 };
                    while let Some(option) = args.get(index) {
                        match option.as_str() {
                            "--worker-questions" if p.get("worker_questions").is_none() => {
                                p["worker_questions"] = json!(true);
                            }
                            "--execution-policy" if p.get("execution_policy").is_none() => {
                                index += 1;
                                p["execution_policy"] = policy_file(arg(index)?)?;
                            }
                            key if key.starts_with("--") => bail!("Invalid assembly option"),
                            _ => break,
                        }
                        index += 1;
                    }
                    if route {
                        ensure!(args.len() == index, "Invalid team-route arguments");
                        p["routing"] = json_input(Path::new(arg(6)?))?;
                        "team_route"
                    } else {
                        if args.len() > index {
                            p["workers"] = json!(&args[index..]);
                        }
                        "team_propose"
                    }
                }
                ("design-start-plan", 5) => {
                    p["digest"] = json!(arg(4)?);
                    "design_start_plan"
                }
                _ => bail!("Invalid discovery arguments. See omni-core --help"),
            };
            call(method, p)?
        }
        "task-workspaces" if args.len() == 2 => call("task_workspaces", json!({"id":number(1)?}))?,
        "task-diff" if args.len() == 4 => call(
            "task_diff",
            json!({"id":number(1)?,"seq":number(2)?,"path":arg(3)?}),
        )?,
        "execution-report" if args.len() == 2 => {
            call("execution_report", json!({"id":number(1)?}))?
        }
        "context-budget" if args.len() == 2 => call("context_budget", json!({"id":number(1)?}))?,
        "draft-summary" if args.len() == 3 => call(
            "chat",
            json!({"id":number(1)?,"key":arg(2)?,
            "text":"Draft a concise project note for my review from this conversation. Include only confirmed decisions. Omit secrets and private note text. Do not save it."}),
        )?,
        "memory" if (2..=4).contains(&args.len()) => call(
            "memory",
            json!({
                "project":fs::canonicalize(arg(1)?)?,
                "before":args.get(2).map(|_|number(2)).transpose()?,
                "limit":args.get(3).map(|_|number(3)).transpose()?
            }),
        )?,
        "save-note" if args.len() == 4 => {
            let mut p = json_input(Path::new(arg(3)?))?;
            ensure!(
                p.is_object() && p.get("project").is_none() && p.get("key").is_none(),
                "Expected a note object without project or key"
            );
            p["project"] = json!(fs::canonicalize(arg(1)?)?);
            p["key"] = json!(arg(2)?);
            call("save_note", p)?
        }
        "forget-note" if args.len() == 5 => call(
            "forget_note",
            json!({
                "project":fs::canonicalize(arg(1)?)?,"id":number(2)?,"version":number(3)?,"key":arg(4)?
            }),
        )?,
        "template" => json!(default_team()),
        "health" | "probe" | "teams" | "stop" if args.len() == 1 => call(command, json!({}))?,
        "extensions" | "pin-skills"
            if args.len() == 3 || (command == "extensions" && args.len() == 2) =>
        {
            let mut q = json!({"project":fs::canonicalize(arg(1)?)?});
            if args.len() == 3 {
                q["team"] = team(arg(2)?)?;
            }
            let report = call("extensions", q.clone())?;
            if command == "pin-skills" {
                let mut roster: Vec<Agent> = serde_json::from_value(q["team"].take())?;
                for a in &mut roster {
                    let check = &report["agents"][&a.name];
                    ensure!(
                        check["ready"] == true,
                        "Review skill issues for {} before pinning",
                        a.name
                    );
                    a.skill_pins = serde_json::from_value(check["skill_pins"].clone())?;
                }
                validate_team(&roster)?;
                json!(roster)
            } else {
                report
            }
        }
        "github-tracking" if args.len() == 2 => call("github_tracking", json!({"id":number(1)?}))?,
        "github-refresh" if args.len() == 3 => {
            omni_native::integration::github_refresh(&h, number(1)?, arg(2)?)?
        }
        "github-status" if args.len() == 2 => call("github_status", json!({"id":number(1)?}))?,
        "github-check" | "github-draft" if args.len() == 6 => omni_native::integration::github(
            &h,
            number(1)?,
            arg(2)?,
            arg(3)?,
            arg(4)?,
            arg(5)?,
            command == "github-draft",
        )?,
        "git-status" if args.len() == 2 => call("git_status", json!({"id":number(1)?}))?,
        "ship-draft" if args.len() == 3 => {
            call("ship_draft", json!({"id":number(1)?,"digest":arg(2)?}))?
        }
        "git-commit" if args.len() == 3 => {
            return omni_native::integration::commit_branch(&h, number(1)?, arg(2)?);
        }
        "select-patch" | "reject-candidate" if args.len() == 3 => call(
            "decide_candidate",
            json!({"id":number(1)?,"digest":arg(2)?,"accept":command=="select-patch"}),
        )?,
        "export-patch" if args.len() == 4 => {
            let mut export = call("export_patch", json!({"id":number(1)?,"digest":arg(2)?}))?;
            let file = Path::new(arg(3)?);
            let dir = file
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let mut temp = tempfile::NamedTempFile::new_in(dir)?;
            let patch = export["patch"].as_str().context("No patch returned")?;
            temp.write_all(patch.as_bytes())?;
            temp.as_file().sync_all()?;
            temp.persist_noclobber(file)
                .context("Select a new patch file")?;
            export.as_object_mut().unwrap().remove("patch");
            export
        }
        "projects" | "providers" if args.len() <= 2 => {
            let mut q = json!({});
            if args.len() == 2 {
                q[if command == "projects" {
                    "before"
                } else {
                    "id"
                }] = json!(number(1)?);
            }
            call(command, q)?
        }
        "history" => {
            let mut q = json!({});
            for pair in args[1..].chunks(2) {
                let value = pair.get(1).context("Missing history option value")?;
                match pair[0].as_str() {
                    "--before" if q["before"].is_null() => {
                        q["before"] = json!(value.parse::<i64>()?)
                    }
                    "--project" if q["project"].is_null() => {
                        let path = Path::new(value);
                        q["project"] = json!(if path.is_absolute() && !path.exists() {
                            path.to_owned()
                        } else {
                            path.canonicalize()?
                        });
                    }
                    _ => bail!("Unknown or duplicate history option"),
                }
            }
            call(command, q)?
        }
        "conversation" | "timeline" if (2..=4).contains(&args.len()) => {
            let mut q = json!({"id":number(1)?});
            if args.len() > 2 {
                q[if command == "conversation" {
                    "before"
                } else {
                    "after"
                }] = json!(number(2)?);
            }
            if args.len() > 3 {
                q["through"] = json!(number(3)?);
            }
            call(command, q)?
        }
        "team" if args.len() == 2 => team(arg(1)?)?,
        "save" if args.len() == 3 => {
            let path = Path::new(arg(2)?);
            ensure!(
                path.is_file() && path.metadata()?.len() <= 131072,
                "Select a team JSON file up to 128 KiB"
            );
            let roster: Vec<Agent> = serde_json::from_slice(&fs::read(path)?)?;
            validate_team(&roster)?;
            call("save_team", json!({"name":arg(1)?,"team":roster}))?
        }
        "ship" | "snapshot" | "run" | "graph" | "handoff" | "pause" | "resume" | "cancel"
            if args.len() == 2 =>
        {
            call(command, json!({"id":number(1)?}))?
        }
        "recovery-status" if args.len() == 2 => call("recovery_status", json!({"id":number(1)?}))?,
        "recover" if args.len() == 3 => call("recover", json!({"id":number(1)?,"key":arg(2)?}))?,
        "approve-plan" if args.len() == 3 => call(
            "approve_plan",
            json!({"id":number(1)?,"version":number(2)?}),
        )?,
        "request-plan-change" if args.len() == 4 => call(
            "request_plan_change",
            json!({"id":number(1)?,"version":number(2)?,"note":arg(3)?}),
        )?,
        "propose-replan" if args.len() == 4 => call(
            "propose_replan",
            json!({"id":number(1)?,"key":arg(2)?,"text":arg(3)?}),
        )?,
        "replan" if args.len() == 3 => {
            call("replan", json!({"id":number(1)?,"request_id":arg(2)?}))?
        }
        "decide-replan" if args.len() == 6 => call(
            "decide_replan",
            json!({"id":number(1)?,"request_id":arg(2)?,"version":number(3)?,"decision":arg(4)?,"key":arg(5)?}),
        )?,
        "tools" if args.len() == 2 => call("tools", json!({"id":number(1)?}))?,
        "tool-request" if args.len() == 3 => call(
            "tool_request",
            json!({"id":number(1)?,"request_id":arg(2)?}),
        )?,
        "decide-tool" if args.len() == 6 => call(
            "decide_tool",
            json!({"id":number(1)?,"request_id":arg(2)?,"version":number(3)?,"decision":arg(4)?,"key":arg(5)?}),
        )?,
        "quota" if args.len() == 2 => call("quota", json!({"id":number(1)?}))?,
        "quota-policy" if args.len() == 4 => call(
            "set_quota_policy",
            json!({"id":number(1)?,"key":arg(2)?,"max_wait_seconds":number(3)?}),
        )?,
        "reply-preview" if args.len() == 3 => call(
            "reply_preview",
            json!({"id":number(1)?,"message_id":number(2)?}),
        )?,
        "steer" if args.len() == 5 => call(
            "steer",
            json!({"id":number(1)?,"key":arg(2)?,"task_id":arg(3)?,"text":arg(4)?}),
        )?,
        "decide-steering" if args.len() == 6 => call(
            "decide_steering",
            json!({"id":number(1)?,"request_id":arg(2)?,"version":number(3)?,"decision":arg(4)?,"key":arg(5)?}),
        )?,
        "agents" if (2..=3).contains(&args.len()) => {
            let mut p = json!({"id":number(1)?});
            if args.len() == 3 {
                p["through"] = json!(number(2)?);
            }
            call("agents", p)?
        }
        "worker-dialogue" if (2..=3).contains(&args.len()) => {
            let mut p = json!({"id":number(1)?});
            if args.len() == 3 {
                p["task_id"] = json!(arg(2)?);
            }
            call("worker_dialogue", p)?
        }
        "worker-answer" if args.len() == 7 => call(
            "worker_answer",
            json!({"id":number(1)?,"task_id":arg(2)?,"turn_id":number(3)?,"request_id":arg(4)?,"key":arg(5)?,"answers":json_input(Path::new(arg(6)?))?}),
        )?,
        "questions" if (2..=3).contains(&args.len()) => {
            let mut p = json!({"id":number(1)?});
            if args.len() == 3 {
                p["through"] = json!(number(2)?);
            }
            call("questions", p)?
        }
        "answer-questions" if args.len() == 6 => {
            let path = Path::new(arg(5)?);
            ensure!(
                path.is_file() && path.metadata()?.len() <= 16384,
                "Select an answers JSON file up to 16 KiB"
            );
            let value: Value = serde_json::from_slice(&fs::read(path)?)?;
            ensure!(
                value
                    .as_object()
                    .is_some_and(|o| o.len() == 1 && o.contains_key("answers")),
                "Expected only answers"
            );
            call(
                "answer_questions",
                json!({"id":number(1)?,"question_id":arg(2)?,"version":number(3)?,"key":arg(4)?,"answers":value["answers"]}),
            )?
        }
        "chat" if args.len() == 4 => call(
            "chat",
            json!({"id":number(1)?,"key":arg(2)?,"text":arg(3)?}),
        )?,
        "send-lead-message" if args.len() == 3 => {
            call("send_lead_message", json!({"id":number(1)?,"text":arg(2)?}))?
        }
        "recovery-options" if args.len() == 3 => call(
            "recovery_options",
            json!({"id":number(1)?,"task_id":arg(2)?}),
        )?,
        "retry-task" | "reassign-task" if args.len() == 5 => call(
            &command.replace('-', "_"),
            json!({"id":number(1)?,"version":number(2)?,"task_id":arg(3)?,"worker":arg(4)?}),
        )?,
        "send-correction" if args.len() >= 6 => call(
            "send_correction",
            json!({"id":number(1)?,"version":number(2)?,"task_id":arg(3)?,"note":arg(4)?,"finding_ids":&args[5..]}),
        )?,
        "pause-task" | "resume-task" | "stop-turn" | "cancel-task" if args.len() == 4 => call(
            &command.replace('-', "_"),
            json!({"id":number(1)?,"task_id":arg(2)?,"turn_id":number(3)?}),
        )?,
        "events" if (2..=3).contains(&args.len()) => call(
            "events",
            json!({"id":number(1)?,"after":if args.len()==3{number(2)?}else{0}}),
        )?,
        "changes" if args.len() == 2 => return omni_native::integration::changes(&h, number(1)?),
        "integrate" if args.len() == 2 => {
            return omni_native::integration::integrate(&h, number(1)?);
        }
        "watch" if args.len() == 2 => return watch(&h, number(1)?),
        "rehearse" | "live" => {
            let simulation = command == "rehearse";
            let paid = args.len() == 6 && args[5] == "--allow-paid";
            ensure!(
                if simulation {
                    matches!(args.len(), 4 | 5)
                } else {
                    args.len() == 5 || paid
                },
                "Expected PROJECT KEY GOAL and a preset for live mode"
            );
            let roster = if let Some(n) = args.get(4) {
                team(n)?
            } else {
                json!(default_team())
            };
            call(
                "start",
                json!({"project":fs::canonicalize(arg(1)?)?,"key":arg(2)?,"goal":arg(3)?,"rehearsal":simulation,"team":roster,"allow_paid":paid}),
            )?
        }
        "develop" | "coordinate" if args.len() == 6 => call(
            "start",
            json!({"project":fs::canonicalize(arg(1)?)?,"key":arg(2)?,"goal":arg(3)?,
                "rehearsal":false,"coordinated":command=="coordinate","team":team(arg(4)?)?,"test":arg(5)?}),
        )?,
        "retry" => {
            let parent = number(1)?;
            let key = arg(2)?;
            let prior = call("run", json!({"id":parent}))?;
            let mut roster = prior["team"].clone();
            let (mut share, mut paid) = (false, false);
            for (i, option) in args[3..].iter().enumerate() {
                match option.as_str() {
                    "--share-handoff" => share = true,
                    "--allow-paid" => paid = true,
                    n if i == 0 && !n.starts_with('-') => roster = team(n)?,
                    _ => bail!("Invalid retry argument"),
                }
            }
            call(
                "start",
                json!({"project":prior["project"],"key":key,"goal":prior["goal"],"rehearsal":prior["rehearsal"],"team":roster,"test":prior["test"],"coordinated":prior["coordinated"].as_bool().unwrap_or(false),"parent":parent,"allow_paid":paid,"share_handoff":share}),
            )?
        }
        _ => bail!("Unrecognized command or arguments. See omni-core --help"),
    };
    println!("{}", serde_json::to_string_pretty(&data)?);
    Ok(())
}
