//! Memory-only RPC and cleanup checks; no provider launch or Unix socket.
use super::*;
fn fixture() -> (tempfile::TempDir, Shared) {
    let dir = tempfile::tempdir().unwrap();
    let service = Arc::new(Service {
        previews: Arc::default(),
        state: Mutex::new(State {
            home: dir.path().to_owned(),
            db: Store::open(dir.path()).unwrap(),
            active: HashMap::new(),
            discovery: HashMap::new(),
        }),
        delivery: Mutex::new(()),
        executions: Mutex::new(vec![]),
        stopping: AtomicBool::new(false),
        running: AtomicUsize::new(0),
        restart_required: AtomicBool::new(false),
    });
    (dir, service)
}
fn entry(service: &Shared) -> (Arc<Mutex<crate::stream::DiscoveryPreview>>, DiscoveryLease) {
    let p = Arc::new(Mutex::new(crate::stream::DiscoveryPreview::default()));
    p.lock().unwrap().begin("claude", "chat");
    let key = (1, 1);
    service.previews.lock().unwrap().insert(key, p.clone());
    (
        p,
        DiscoveryLease {
            previews: service.previews.clone(),
            key,
        },
    )
}
#[test]
fn k3a_preview_rpc_never_waits_for_the_state_lock_and_uses_ordinary_lane() {
    let (_dir, service) = fixture();
    let (_p, _lease) = entry(&service);
    assert!(matches!(
        Method::parse("v1.discovery_preview").unwrap().lane(),
        Lane::Ordinary
    ));
    let state = service.state.lock().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let other = service.clone();
    let reader = thread::spawn(move || {
        tx.send(dispatch(
            &other,
            "v1.discovery_preview",
            json!({"thread":1,"version":1}),
        ))
        .unwrap();
    });
    let result = rx.recv_timeout(Duration::from_millis(150));
    drop(state);
    reader.join().unwrap();
    assert_eq!(result.unwrap().unwrap()["state"], "waiting");
}
#[test]
fn k3a_cancel_shutdown_unwind_and_unstarted_closure_clear_entries() {
    let (_dir, service) = fixture();
    let (p, lease) = entry(&service);
    let flag = Arc::new(AtomicBool::new(false));
    service
        .state
        .lock()
        .unwrap()
        .discovery
        .insert(1, (1, flag.clone()));
    dispatch(
        &service,
        "v1.discovery_cancel",
        json!({"thread":1,"version":1}),
    )
    .unwrap();
    assert!(flag.load(Ordering::Acquire));
    assert_eq!(p.lock().unwrap().view()["state"], "none");
    drop(lease);
    let (_, lease) = entry(&service);
    // A failed thread spawn drops its closure rather than executing it.
    let unstarted = move || drop(lease);
    drop(unstarted);
    assert_eq!(
        dispatch(
            &service,
            "v1.discovery_preview",
            json!({"thread":1,"version":1})
        )
        .unwrap()["state"],
        "none"
    );
    let (_, lease) = entry(&service);
    let _ = std::panic::catch_unwind(move || {
        let _lease = lease;
        panic!("synthetic failure");
    });
    assert_eq!(
        dispatch(
            &service,
            "v1.discovery_preview",
            json!({"thread":1,"version":1})
        )
        .unwrap()["state"],
        "none"
    );
    let (p, _lease) = entry(&service);
    service.clear_previews();
    assert_eq!(p.lock().unwrap().view()["state"], "none");
}
#[test]
fn k3a_failed_settlement_never_leaves_a_preview_entry() {
    let (dir, service) = fixture();
    let (_, lease) = entry(&service);
    let project = dir.path().canonicalize().unwrap().join("project");
    fs::create_dir(&project).unwrap();
    let mut state = service.state.lock().unwrap();
    let t = state
        .db
        .discovery_open(
            from_value(json!({"project":project,"provider":"claude","key":"open"})).unwrap(),
        )
        .unwrap()["thread"]
        .as_i64()
        .unwrap();
    assert_eq!(t, 1);
    let ResultStep::Pending(turn) = state
        .db
        .discovery_action(
            "v1.discovery_send",
            json!({"thread":t,"version":0,"key":"send","text":"hello"}),
            true,
            None,
        )
        .unwrap()
    else {
        panic!("pending expected")
    };
    rusqlite::Connection::open(dir.path().join("core.sqlite3")).unwrap().execute_batch("CREATE TRIGGER block_finish BEFORE UPDATE ON discovery_steps BEGIN SELECT RAISE(ABORT,'synthetic write failure'); END;").unwrap();
    drop(state);
    service.running.store(1, Ordering::Release);
    finish_discovery(
        &service,
        &turn,
        Ok("{\"reply\":\"safe\"}".into()),
        &AtomicBool::new(false),
    );
    assert!(service.restart_required.load(Ordering::Acquire));
    assert_eq!(
        dispatch(
            &service,
            "v1.discovery_preview",
            json!({"thread":1,"version":1})
        )
        .unwrap()["state"],
        "none"
    );
    drop(lease);
}
