//! Real dispatch and SQLite, without a Unix socket or provider sandbox.
use super::*;
use crate::store::discovery::reading::{Reader, Request, identity};
use std::sync::mpsc;

#[test]
fn project_read_scanning_keeps_controls_below_500ms_and_cancel_ends_scan() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let project = root.join("project");
    fs::create_dir(&project).unwrap();
    for n in 0..2000 {
        fs::write(project.join(format!("a{n:04}.rs")), "checkout synthetic\n").unwrap();
    }
    let mut db = Store::open(&root).unwrap();
    let Started::New(launch)=db.start(from_value(json!({"key":"scan","goal":"test","project":project,"team":crate::default_team(),"rehearsal":true})).unwrap(),true).unwrap()else{panic!("new run expected")};
    let id = launch.id;
    let cancel = Arc::new(AtomicBool::new(false));
    let service = Arc::new(Service {
        previews: Arc::default(),
        state: Mutex::new(State {
            home: root.clone(),
            db,
            active: HashMap::from([(id, Control::default())]),
            discovery: HashMap::from([(1, (1, cancel.clone()))]),
        }),
        delivery: Mutex::new(()),
        executions: Mutex::new(vec![]),
        stopping: AtomicBool::new(false),
        running: AtomicUsize::new(1),
        restart_required: AtomicBool::new(false),
    });
    struct CancelOnDrop(Arc<AtomicBool>);
    impl Drop for CancelOnDrop {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Release);
        }
    }
    let p = project.to_str().unwrap();
    let mut reader = Reader::new(p, &identity(p).unwrap());
    let (started, ready) = mpsc::channel();
    let (ended, finished) = mpsc::channel();
    let mut first = true;
    reader.visit = Some(Box::new(move || {
        if first {
            first = false;
            started.send(()).unwrap();
        }
        // Test-only pacing keeps the actual scan live during control dispatch.
        thread::sleep(Duration::from_millis(2));
    }));
    thread::scope(|scope| {
        let signal = cancel.clone();
        scope.spawn(move || {
            let q: Request = from_value(json!({"search":"absent"})).unwrap();
            let result = reader.read(&q, &signal);
            ended.send(result.0).unwrap();
        });
        let _cleanup = CancelOnDrop(cancel.clone());
        ready.recv_timeout(Duration::from_secs(2)).unwrap();
        for (method, params) in [
            ("v1.health", json!({})),
            ("v1.snapshot", json!({"id":id})),
            ("v1.cancel", json!({"id":id})),
            ("v1.discovery_cancel", json!({"thread":1,"version":1})),
        ] {
            let start = Instant::now();
            dispatch(&service, method, params).unwrap();
            assert!(
                start.elapsed() < Duration::from_millis(500),
                "{method} delayed during scan"
            );
        }
        let start = Instant::now();
        let outcome = finished.recv_timeout(Duration::from_millis(500)).unwrap();
        assert_eq!(outcome["reason"], "Read cancelled");
        assert!(start.elapsed() < Duration::from_millis(500));
    });
}
