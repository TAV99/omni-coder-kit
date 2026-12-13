//! Private Unix IPC. Database locks are never held across model or socket calls.
use crate::{
    Agent,
    client::{MAX_REQUEST, MAX_RESPONSE, private_dir, read_frame},
    engine, provider,
    store::{Launch, Started, Store},
};
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, from_value, json};
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Write},
    os::unix::{
        fs::{DirBuilderExt, FileTypeExt, OpenOptionsExt},
        net::{UnixListener, UnixStream},
    },
    path::Path,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

#[derive(Default)]
struct Control {
    cancelled: Arc<AtomicBool>,
    paused: bool,
    wake: Arc<Condvar>,
}

struct State {
    stopping: bool,
    db: Store,
    active: HashMap<i64, Control>,
}
type Shared = Arc<Mutex<State>>;
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    jsonrpc: String,
    id: Value,
    method: String,
    params: Value,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Preset {
    name: String,
    team: Vec<Agent>,
}

fn execute(shared: Shared, launch: Launch, cancel: Arc<AtomicBool>) {
    let Launch {
        id,
        job,
        handoff,
        resume,
    } = launch;
    let event_failed = AtomicBool::new(false);
    let emit = |phase: &str, name: &str, kind: &str, message: &str| {
        let mut state = shared.lock().unwrap();
        // Never suspend a provider in the middle of a call. Its next event waits
        // here until the user resumes or cancels the run.
        while state.active[&id].paused && !cancel.load(Ordering::SeqCst) {
            let wake = state.active[&id].wake.clone();
            state = wake.wait(state).unwrap();
        }
        if cancel.load(Ordering::SeqCst) {
            return;
        }
        if let Err(e) = state.db.update(id, phase, name, kind, message)
            && !cancel.swap(true, Ordering::SeqCst)
        {
            eprintln!("Run {id} could not save activity: {e}");
            event_failed.store(true, Ordering::SeqCst);
            state.active[&id].wake.notify_all();
        }
    };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        engine::run_job(&job, &cancel, &emit, &handoff, resume)
    }))
    .unwrap_or_else(|_| Err(anyhow::anyhow!("Execution interrupted by a runtime error")));
    let mut state = shared.lock().unwrap();
    let result = if event_failed.load(Ordering::SeqCst) {
        Err(anyhow::anyhow!("Activity persistence failed"))
    } else {
        result
    };
    if let Err(err) = state.db.finish(id, result) {
        eprintln!("Failed to settle run {id}: {err}. Restart required for recovery.");
    }
    state.active.remove(&id);
}

fn dispatch(shared: &Shared, method: &str, params: Value) -> Result<Value> {
    let id = || params["id"].as_i64().context("Expected a numeric run ID");
    ensure!(params.is_object(), "Expected an object");
    if method == "v1.probe" {
        return Ok(json!(provider::probe()));
    }
    let mut state = shared
        .lock()
        .map_err(|_| anyhow::anyhow!("Service requires restart"))?;
    ensure!(!state.stopping, "Service is shutting down");
    match method {
        "v1.stop" => {
            ensure!(
                state.active.is_empty(),
                "Wait for active runs or cancel them first"
            );
            state.stopping = true;
            Ok(json!({"stopping":true}))
        }
        "v1.health" => Ok(
            json!({"protocol":1,"pid":std::process::id(),"running":state.active.len(),"version":env!("CARGO_PKG_VERSION")}),
        ),
        "v1.history" => state.db.history(params["before"].as_i64()),
        "v1.events" => state
            .db
            .events(id()?, params["after"].as_i64().unwrap_or(0)),
        "v1.graph" => state.db.graph(id()?),
        "v1.run" => state.db.run(id()?),
        "v1.handoff" => Ok(json!(state.db.handoff(id()?)?)),
        "v1.teams" => Ok(json!(state.db.teams()?)),
        "v1.team" => {
            Ok(json!(state.db.team(
                params["name"].as_str().context("Expected a team name")?
            )?))
        }
        "v1.save_team" => {
            let preset: Preset = from_value(params)?;
            state.db.save(&preset.name, &preset.team)?;
            Ok(json!({"saved":preset.name}))
        }
        "v1.pause" | "v1.resume" => {
            let id = id()?;
            let pause = method == "v1.pause";
            let control = state.active.get(&id).context("Run is not active")?;
            ensure!(
                !control.cancelled.load(Ordering::SeqCst),
                "Cancellation in progress"
            );
            if control.paused != pause {
                state.db.pause(id, pause)?;
                let control = state.active.get_mut(&id).unwrap();
                control.paused = pause;
                if !pause {
                    control.wake.notify_all();
                }
            }
            Ok(json!({"id":id,"status":if pause{"paused"}else{"running"}}))
        }
        "v1.cancel" => {
            let id = id()?;
            let cancel = state
                .active
                .get(&id)
                .context("Run is not active")?
                .cancelled
                .clone();
            if !cancel.load(Ordering::SeqCst) {
                state.db.cancel(id)?;
                cancel.store(true, Ordering::SeqCst);
                state.active[&id].wake.notify_all();
            }
            Ok(json!({"id":id,"status":"cancelling"}))
        }
        "v1.start" => {
            let capacity = state.active.len() < 4;
            let launch = match state.db.start(from_value(params)?, capacity)? {
                Started::Existing(id) => return Ok(json!({"id":id,"replayed":true})),
                Started::New(launch) => launch,
            };
            let id = launch.id;
            let flag = Arc::new(AtomicBool::new(false));
            state.active.insert(
                id,
                Control {
                    cancelled: flag.clone(),
                    ..Control::default()
                },
            );
            let service = shared.clone();
            if let Err(err) = thread::Builder::new()
                .name(format!("run-{id}"))
                .spawn(move || execute(service, launch, flag))
            {
                state.active.remove(&id);
                state.db.finish(id, Err(err.into()))?;
                bail!("Could not launch run {id}");
            }
            Ok(json!({"id":id,"replayed":false}))
        }
        _ => bail!("Unknown method or protocol version"),
    }
}

fn respond(mut stream: UnixStream, shared: &Shared) -> Result<()> {
    let timeout = Some(Duration::from_secs(4));
    stream.set_write_timeout(timeout)?;
    stream.set_read_timeout(timeout)?;
    let mut id = Value::Null;
    let mut code = -32700;
    let result = (|| -> Result<Value> {
        let packet: Value = serde_json::from_slice(&read_frame(&mut stream, MAX_REQUEST)?)?;
        code = -32600;
        let req: Envelope = from_value(packet)?;
        ensure!(
            req.jsonrpc == "2.0"
                && (req.id.is_i64() || req.id.as_str().is_some_and(|s| s.len() <= 128)),
            "Invalid request"
        );
        id = req.id;
        code = -32000;
        dispatch(shared, &req.method, req.params)
    })();
    let mut response = json!({"jsonrpc":"2.0","id":id});
    match result {
        Ok(value) => response["result"] = value,
        Err(e) => {
            response["error"] =
                json!({"code":code,"message":e.to_string().chars().take(512).collect::<String>()})
        }
    }
    let mut data = serde_json::to_vec(&response)?;
    data.push(b'\n');
    ensure!(data.len() <= MAX_RESPONSE, "Response too large");
    stream.write_all(&data)?;
    Ok(())
}

fn acquire(home: &Path) -> Result<File> {
    match fs::DirBuilder::new().mode(0o700).create(home) {
        Ok(()) => {}
        Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e.into()),
    }
    private_dir(home)?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(home.join("core.lock"))?;
    lock.try_lock()
        .context("Another Core owns this data directory")?;
    Ok(lock)
}

pub fn serve(home: &Path) -> Result<()> {
    let _lock = acquire(home)?;
    let path = home.join("core.sock");
    if let Ok(meta) = path.symlink_metadata() {
        ensure!(
            meta.file_type().is_socket(),
            "Refusing to replace a non-socket file"
        );
        fs::remove_file(&path)?;
    }
    let db = Store::open(home)?;
    let listener = UnixListener::bind(&path)
        .context("Could not bind local socket. Choose a shorter OMNI_NATIVE_HOME")?;
    let shared = Arc::new(Mutex::new(State {
        stopping: false,
        db,
        active: HashMap::new(),
    }));
    // A bounded queue prevents clients that stall mid-frame from creating unbounded threads.
    let (send, recv) = std::sync::mpsc::sync_channel::<UnixStream>(12);
    let recv = Arc::new(Mutex::new(recv));
    let mut threads = Vec::new();
    for _ in 0..6 {
        let recv = recv.clone();
        let shared = shared.clone();
        let path = path.clone();
        threads.push(thread::spawn(move || {
            loop {
                let next = recv.lock().unwrap().recv();
                let Ok(stream) = next else { break };
                let _ = respond(stream, &shared);
                if shared.lock().unwrap().stopping {
                    // Wake the blocking accept loop without polling while idle.
                    let _ = UnixStream::connect(&path);
                    break;
                }
            }
        }));
    }
    for connection in listener.incoming() {
        match connection {
            Ok(stream) => {
                if shared.lock().unwrap().stopping {
                    break;
                }
                let _ = send.try_send(stream);
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e.into()),
        }
    }
    drop(listener);
    drop(send);
    for worker in threads {
        let _ = worker.join();
    }
    fs::remove_file(path)?;
    Ok(())
}
