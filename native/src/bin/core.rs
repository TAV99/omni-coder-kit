//! Terminal client and entry point for the single-writer service.
use anyhow::{Context, Result, bail, ensure};
use omni_native::{
    Agent,
    client::{home, request},
    default_team,
    service::serve,
    validate_team,
};
use serde_json::{Value, json};
use std::{
    env, fs,
    os::unix::process::CommandExt,
    path::Path,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const HELP: &str = r#"Omni Core · native workspace service
  serve                                      own the local socket in the foreground
  up | health | stop                         manage a background Core
  probe                                      check installed provider binaries
  template                                   print an editable default team
  save NAME FILE | teams | team NAME         store and inspect team presets
  rehearse PROJECT KEY GOAL [PRESET]         local simulation, no providers
  live PROJECT KEY GOAL PRESET [--allow-paid]
  develop PROJECT KEY GOAL PRESET TEST_FILE   CLI-only edits and isolated tests
  coordinate PROJECT KEY GOAL PRESET TEST_FILE   CLI-only task graph and merged tests
  graph ID                                    inspect revisions, executors and file conflicts
  retry ID KEY [PRESET] [--share-handoff] [--allow-paid]
  history | run ID | handoff ID | pause ID | resume ID | cancel ID
  events ID [AFTER] | watch ID               read durable activity

Each KEY identifies one submission. Reuse it only for identical input.
Live calls send the goal, scoped inputs, selected skills and team handoffs to providers.
Use a new run for changed goals. Coordinate supports per-worker fallback_workers.
A same-team retry can reuse valid tasks from a partially completed graph.
Use changes ID to inspect and integrate ID for interactive local approval.
No command commits or publishes."#;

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
fn main() -> Result<()> {
    let args: Vec<String> = env::args().skip(1).collect();
    let command = args.first().map(String::as_str).unwrap_or("help");
    let h = home()?;
    let call = |method: &str, params| request(&h, method, params);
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
        "template" => json!(default_team()),
        "health" | "probe" | "teams" | "history" | "stop" if args.len() == 1 => {
            call(command, json!({}))?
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
        "run" | "graph" | "handoff" | "pause" | "resume" | "cancel" if args.len() == 2 => {
            call(command, json!({"id":number(1)?}))?
        }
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
