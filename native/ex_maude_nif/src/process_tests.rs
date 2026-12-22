//! Exercises ownership with small shell children instead of Maude. The
//! counters are process-wide, so tests that use them hold `serial()`.

use super::*;
use std::cell::Cell;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

const LIMIT: usize = 1024 * 1024;
static SERIAL: Mutex<()> = Mutex::new(());

thread_local! {
    static FAILING_THREAD: Cell<Option<&'static str>> = const { Cell::new(None) };
}

pub fn thread_should_fail(name: &str) -> bool {
    FAILING_THREAD.with(|failing| failing.get() == Some(name))
}

/// Waits for the previous test's cleanup, which may outlive its lock.
fn serial() -> MutexGuard<'static, ()> {
    let guard = lock(&SERIAL);
    eventually("earlier cleanup", || status() == (0, 0));
    guard
}

struct Script(PathBuf);

impl Script {
    fn new(name: &str, body: &str) -> Self {
        let path = std::env::temp_dir().join(format!("ex_maude_{}_{name}", std::process::id()));
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        Self(path)
    }

    fn spawn(&self) -> Result<Interpreter, ProcessError> {
        Interpreter::spawn(self.0.to_str().unwrap())
    }
}

impl Drop for Script {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

const ECHO: &str =
    "printf 'Maude> '; while IFS= read -r l; do printf '%s\\nMaude> ' \"got:$l\"; done";

fn within(ms: u64) -> Deadline {
    Deadline::new(ms, None).unwrap()
}

fn eventually(what: &str, check: impl Fn() -> bool) {
    let end = Instant::now() + Duration::from_secs(5);
    while !check() {
        assert!(Instant::now() < end, "timed out waiting for {what}");
        thread::sleep(Duration::from_millis(5));
    }
}

fn process_exists(pid: u32) -> bool {
    Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stderr(Stdio::null())
        .status()
        .unwrap()
        .success()
}

#[test]
fn release_reaps_the_child_and_settles_the_counters() {
    let _serial = serial();
    let script = Script::new("release", ECHO);
    let interpreter = script.spawn().unwrap();
    interpreter.await_prompt(within(5000), LIMIT).unwrap();
    assert_eq!(status(), (1, 0));
    assert_eq!(
        interpreter.execute("hi".into(), within(5000), LIMIT),
        Ok("got:hi".into())
    );
    let pid = interpreter.pid().unwrap();

    interpreter.release();
    interpreter.release();
    eventually("cleanup", || interpreter.cleaned());
    assert_eq!(status(), (0, 0));
    assert!(!process_exists(pid));
    assert!(!interpreter.alive());
}

#[test]
fn an_expired_command_is_never_written() {
    let _serial = serial();
    let script = Script::new("expired", ECHO);
    let interpreter = script.spawn().unwrap();
    interpreter.await_prompt(within(5000), LIMIT).unwrap();

    let expired = Deadline::new(5000, Some(Duration::ZERO)).unwrap();
    assert_eq!(
        interpreter.execute("stale".into(), expired, LIMIT),
        Err(ProcessError::Expired)
    );

    // The writer applies the same check to a request that expires in its queue.
    let (reply, written) = bounded(1);
    lock(&interpreter.writer)
        .as_ref()
        .unwrap()
        .send(WriteRequest {
            command: "queued".into(),
            deadline: expired,
            reply,
        })
        .unwrap();
    assert_eq!(written.recv().unwrap(), Err(ProcessError::Expired));

    assert_eq!(
        interpreter.execute("next".into(), within(5000), LIMIT),
        Ok("got:next".into())
    );
}

#[test]
fn the_smaller_of_timeout_and_remaining_budget_wins() {
    let long = Duration::from_secs(60);
    assert!(within(100).remaining() <= Duration::from_millis(100));
    assert!(Deadline::new(100, Some(long)).unwrap().remaining() <= Duration::from_millis(100));
    assert!(Deadline::new(60_000, Some(Duration::ZERO))
        .unwrap()
        .passed());
}

#[test]
fn release_unblocks_a_reader_stuck_on_a_full_channel() {
    let _serial = serial();
    let script = Script::new("flood", "while :; do printf '%4096s' x; done");
    let interpreter = script.spawn().unwrap();
    eventually("a full channel", || interpreter.rx.is_full());

    // The receiver stays alive here, as it does during an explicit stop.
    interpreter.release();
    eventually("cleanup", || interpreter.cleaned());
    assert_eq!(status(), (0, 0));
}

#[test]
fn release_unblocks_a_writer_stuck_on_a_full_pipe() {
    let _serial = serial();
    let script = Script::new("blocked", "printf 'Maude> '; kill -STOP $$");
    let interpreter = script.spawn().unwrap();
    interpreter.await_prompt(within(5000), LIMIT).unwrap();
    assert_eq!(
        interpreter.execute("x".repeat(1_000_000), within(50), LIMIT),
        Err(ReadError::Timeout(50).into())
    );
    interpreter.release();
    eventually("cleanup", || interpreter.cleaned());
}

#[test]
fn release_wakes_an_execution_in_progress() {
    let _serial = serial();
    let script = Script::new("wake", "printf 'Maude> '; kill -STOP $$");
    let interpreter = script.spawn().unwrap();
    interpreter.await_prompt(within(5000), LIMIT).unwrap();
    let started = Instant::now();

    thread::scope(|scope| {
        let running = scope.spawn(|| interpreter.execute("hang".into(), within(30_000), LIMIT));
        thread::sleep(Duration::from_millis(50));
        interpreter.release();
        assert_eq!(running.join().unwrap(), Err(ReadError::Eof.into()));
    });
    assert!(started.elapsed() < Duration::from_secs(5));
    eventually("cleanup", || interpreter.cleaned());
}

#[test]
fn a_failed_thread_never_leaves_an_unowned_child() {
    let _serial = serial();
    let script = Script::new("threads", ECHO);

    for name in ["maude-cleanup", "maude-reader", "maude-writer"] {
        LAST_SPAWNED_PID.store(0, Ordering::Relaxed);
        FAILING_THREAD.with(|failing| failing.set(Some(name)));
        let error = script.spawn().err().unwrap();
        FAILING_THREAD.with(|failing| failing.set(None));

        assert!(
            matches!(error, ProcessError::Read(ReadError::Io(ref m)) if m.contains(name)),
            "{error:?}"
        );
        eventually("cleanup", || status() == (0, 0));
        match last_spawned_pid() {
            // Without a cleanup owner the child must not be spawned at all.
            0 => assert_eq!(name, "maude-cleanup"),
            pid => assert!(!process_exists(pid)),
        }
    }
}

#[test]
fn a_failed_spawn_returns_its_reservation() {
    let _serial = serial();
    assert!(Interpreter::spawn("/nonexistent/maude").is_err());
    eventually("the reservation", || status() == (0, 0));
}

#[test]
fn dropping_many_interpreters_cleans_up_every_one() {
    let _serial = serial();
    let script = Script::new("many", ECHO);
    let interpreters: Vec<_> = (0..16).map(|_| script.spawn().unwrap()).collect();
    let pids: Vec<_> = interpreters.iter().filter_map(Interpreter::pid).collect();
    assert_eq!(status().0, 16);

    drop(interpreters);
    eventually("cleanup", || status() == (0, 0));
    assert!(pids.into_iter().all(|pid| !process_exists(pid)));
}

#[test]
fn a_descendant_holding_the_pipe_stays_counted_until_it_exits() {
    let _serial = serial();
    let script = Script::new("descendant", "sleep 1 & printf 'Maude> '; wait");
    let interpreter = script.spawn().unwrap();
    interpreter.await_prompt(within(5000), LIMIT).unwrap();

    interpreter.release();
    thread::sleep(Duration::from_millis(200));
    assert!(!interpreter.cleaned());
    assert_eq!(status(), (1, 1));
    eventually("cleanup", || interpreter.cleaned());
}

#[test]
fn draining_refuses_new_interpreters() {
    let _serial = serial();
    let script = Script::new("drain", ECHO);
    close_admission();
    let refused = script.spawn().err();
    DRAINING.store(false, Ordering::SeqCst);
    assert_eq!(refused, Some(ProcessError::Draining));
    assert_eq!(status(), (0, 0));
}
