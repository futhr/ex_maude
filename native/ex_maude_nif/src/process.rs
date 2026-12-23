//! Ownership of one Maude child and its I/O threads, independent of the BEAM.
//!
//! Every interpreter reserves a cleanup thread *before* its child is spawned.
//! Releasing the interpreter ends the child and hands it, with the reader and
//! writer handles, to that thread. Release therefore never waits or creates a
//! thread, which makes it safe in a resource destructor, and unfinished
//! cleanup always has an owner that is still counted by [`status`].
//!
//! The child is normally `maude_guard`, which runs Maude in a process group of
//! its own. The guard's standard error is the read end of a pipe that only
//! this library holds open and never writes to. Closing it is the only request
//! the guard needs: it kills Maude's whole group and exits. The kernel closes
//! it as well when the VM dies in any way, so nothing has to run for an
//! interpreter to be ended, and no process id is ever signalled.

use crate::response::{self, ReadError, ReaderMsg};
use crossbeam_channel::{bounded, select, Receiver, RecvTimeoutError, Sender, TryRecvError};
use std::convert::Infallible;
use std::io::{Read, Write};
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use std::os::unix::process::CommandExt;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const READER_BUF_SIZE: usize = 4096;
const READER_CHANNEL_CAPACITY: usize = 64;
const MAX_REAP_PAUSE: Duration = Duration::from_millis(50);

const MAUDE_ARGS: [&str; 4] = ["-no-banner", "-no-wrap", "-no-advise", "-interactive"];

/// One spawn at a time: where a pipe cannot be created close-on-exec in one
/// step, a concurrent spawn could otherwise hand a lifeline to a stranger.
static SPAWNING: Mutex<()> = Mutex::new(());
static LAST_SPAWNED_PID: AtomicU32 = AtomicU32::new(0);
static OWNED: AtomicUsize = AtomicUsize::new(0);
static CLEANING: AtomicUsize = AtomicUsize::new(0);
static DRAINING: AtomicBool = AtomicBool::new(false);

#[derive(Debug, PartialEq, Eq)]
pub enum ProcessError {
    /// The deadline passed before any byte was written to the interpreter.
    Expired,
    /// The host is draining and accepts no new interpreters.
    Draining,
    Read(ReadError),
}

impl From<ReadError> for ProcessError {
    fn from(error: ReadError) -> Self {
        Self::Read(error)
    }
}

fn io_error(message: String) -> ProcessError {
    ProcessError::Read(ReadError::Io(message))
}

/// One operation's end, with the caller's original allowance for reporting.
#[derive(Clone, Copy)]
pub struct Deadline {
    at: Instant,
    timeout_ms: u64,
}

impl Deadline {
    /// Ends after `timeout_ms`, or after `remaining` when that is sooner.
    pub fn new(timeout_ms: u64, remaining: Option<Duration>) -> Result<Self, ProcessError> {
        let timeout = Duration::from_millis(timeout_ms);
        let allowance = remaining.map_or(timeout, |remaining| remaining.min(timeout));
        let at = Instant::now()
            .checked_add(allowance)
            .ok_or_else(|| io_error("deadline is out of range".into()))?;
        Ok(Self { at, timeout_ms })
    }

    fn remaining(&self) -> Duration {
        self.at.saturating_duration_since(Instant::now())
    }

    fn passed(&self) -> bool {
        self.remaining().is_zero()
    }

    fn timeout(&self) -> ProcessError {
        ReadError::Timeout(self.timeout_ms).into()
    }
}

struct WriteRequest {
    command: String,
    deadline: Deadline,
    reply: Sender<Result<(), ProcessError>>,
}

struct CleanupJob {
    child: Child,
    threads: Vec<JoinHandle<()>>,
}

/// Counts an interpreter from before its spawn until its cleanup has finished.
struct Admission;

impl Admission {
    fn request() -> Result<Self, ProcessError> {
        // Count first: a concurrent drain sees either this admission or refuses it.
        OWNED.fetch_add(1, Ordering::SeqCst);
        let admission = Self;
        if DRAINING.load(Ordering::SeqCst) {
            return Err(ProcessError::Draining);
        }
        Ok(admission)
    }
}

impl Drop for Admission {
    fn drop(&mut self) {
        OWNED.fetch_sub(1, Ordering::SeqCst);
    }
}

/// Maude's stdout and stderr share one OS pipe. Combining the descriptors in
/// the child preserves write order: if separate reader threads were merged in
/// user space, a prompt from stdout could overtake an error from stderr and
/// leak that error into the following command's response.
pub struct Interpreter {
    child: Mutex<Option<Child>>,
    /// The guard ends the interpreter when this closes. `None` without a guard.
    lifeline: Mutex<Option<os_pipe::PipeWriter>>,
    /// Whether the child is a guard. Fixed at spawn: two releases can overlap,
    /// and the one that finds the lifeline already taken must not conclude
    /// that the child may be signalled by process id.
    guarded: bool,
    writer: Mutex<Option<Sender<WriteRequest>>>,
    /// Dropping this wakes a reader that is blocked on a full output channel.
    cancel: Mutex<Option<Sender<Infallible>>>,
    cleanup: Mutex<Option<Sender<CleanupJob>>>,
    /// Disconnects once the child is reaped and every thread is joined.
    cleaned: Receiver<Infallible>,
    threads: Mutex<Vec<JoinHandle<()>>>,
    rx: Receiver<ReaderMsg>,
    pending: Mutex<Vec<u8>>,
}

impl Interpreter {
    /// Spawns the child and its threads. The caller still has to wait for the
    /// first prompt with [`Interpreter::await_prompt`].
    ///
    /// With `guard`, the path of `maude_guard`, the interpreter runs behind it
    /// and `maude_path` has to name the executable itself. Without one, Maude
    /// is the direct child and is signalled by process id on release.
    pub fn spawn(maude_path: &str, guard: Option<&str>) -> Result<Self, ProcessError> {
        let admission = Admission::request()?;
        let (cleanup, cleaned) = spawn_cleanup_owner(admission)?;
        let spawning = lock(&SPAWNING);

        let (output_reader, output_writer) =
            os_pipe::pipe().map_err(|e| io_error(format!("output pipe failed: {e}")))?;

        let (mut command, lifeline) = match guard {
            Some(guard) => {
                // The guard would report a missing program only as an exit code.
                startable(maude_path)?;
                let (lifeline_reader, lifeline) =
                    os_pipe::pipe().map_err(|e| io_error(format!("lifeline pipe failed: {e}")))?;
                let mut command = Command::new(guard);
                command
                    .arg("--lifeline-stderr")
                    .arg(maude_path)
                    .stderr(Stdio::from(lifeline_reader));
                // Out of the VM's group, so that a terminal interrupt meant
                // for the VM does not end the interpreter.
                #[cfg(unix)]
                command.process_group(0);
                (command, Some(lifeline))
            }
            None => {
                let error_writer = output_writer
                    .try_clone()
                    .map_err(|e| io_error(format!("output pipe clone failed: {e}")))?;
                let mut command = Command::new(maude_path);
                command.stderr(Stdio::from(error_writer));
                (command, None)
            }
        };

        let spawned = command
            .args(MAUDE_ARGS)
            .stdin(Stdio::piped())
            .stdout(Stdio::from(output_writer))
            .spawn()
            .map_err(|e| io_error(format!("spawn failed: {e}")));
        // The command holds this side's copies of the child's descriptors.
        drop(command);
        drop(spawning);
        let mut child = spawned?;

        LAST_SPAWNED_PID.store(child.id(), Ordering::Relaxed);
        let stdin = child.stdin.take();

        // Bound unread native output so a busy interpreter cannot outrun the NIF
        // caller and allocate an unbounded queue between scheduler turns.
        let (tx, rx) = bounded(READER_CHANNEL_CAPACITY);
        let (cancel, cancelled) = bounded(0);
        let (writer, requests) = bounded(1);

        // From here on, any early return drops this value and releases the child.
        let interpreter = Self {
            child: Mutex::new(Some(child)),
            guarded: lifeline.is_some(),
            lifeline: Mutex::new(lifeline),
            writer: Mutex::new(Some(writer)),
            cancel: Mutex::new(Some(cancel)),
            cleanup: Mutex::new(Some(cleanup)),
            cleaned,
            threads: Mutex::new(Vec::new()),
            rx,
            pending: Mutex::new(Vec::new()),
        };

        let stdin = stdin.ok_or_else(|| io_error("failed to capture stdin".into()))?;
        let reader = spawn_thread("maude-reader", move || {
            read_output(output_reader, &tx, &cancelled)
        })?;
        lock(&interpreter.threads).push(reader);
        let writer = spawn_thread("maude-writer", move || write_commands(stdin, &requests))?;
        lock(&interpreter.threads).push(writer);

        Ok(interpreter)
    }

    pub fn await_prompt(&self, deadline: Deadline, limit: usize) -> Result<String, ProcessError> {
        Ok(response::read_until_deadline(
            &self.rx,
            &self.pending,
            deadline.timeout_ms,
            limit,
            deadline.at,
        )?)
    }

    /// Runs one command. Only [`ProcessError::Expired`] guarantees that nothing
    /// was written; after any other error the session state is unknown.
    pub fn execute(
        &self,
        command: String,
        deadline: Deadline,
        limit: usize,
    ) -> Result<String, ProcessError> {
        if deadline.passed() {
            return Err(ProcessError::Expired);
        }

        let writer = lock(&self.writer).as_ref().cloned().ok_or(ReadError::Eof)?;
        let (reply, written) = bounded(1);
        let request = WriteRequest {
            command,
            deadline,
            reply,
        };
        writer
            .send_timeout(request, deadline.remaining())
            .map_err(|_| deadline.timeout())?;

        match written.recv_timeout(deadline.remaining()) {
            Ok(result) => result?,
            Err(RecvTimeoutError::Timeout) => return Err(deadline.timeout()),
            Err(RecvTimeoutError::Disconnected) => return Err(ReadError::Eof.into()),
        }

        let output = self.await_prompt(deadline, limit)?;
        if deadline.passed() {
            return Err(deadline.timeout());
        }
        Ok(output)
    }

    /// The direct child: the guard, or Maude itself without one.
    pub fn pid(&self) -> Option<u32> {
        lock(&self.child).as_ref().map(Child::id)
    }

    pub fn alive(&self) -> bool {
        lock(&self.child)
            .as_mut()
            .is_some_and(|child| matches!(child.try_wait(), Ok(None)))
    }

    /// Ends the child and hands everything to the cleanup thread. Idempotent,
    /// and never waits for the child or for a thread.
    pub fn release(&self) {
        lock(&self.writer).take();
        lock(&self.cancel).take();
        // Closing the lifeline is the whole request to a guard.
        lock(&self.lifeline).take();

        let Some(mut child) = lock(&self.child).take() else {
            return;
        };
        // Without a guard the child is signalled by process id. One the kernel
        // has already reaped may have lost its id to an unrelated process, so
        // only one that is still running is signalled.
        if !self.guarded && matches!(child.try_wait(), Ok(None)) {
            let _ = child.kill();
        }
        let threads = std::mem::take(&mut *lock(&self.threads));

        CLEANING.fetch_add(1, Ordering::SeqCst);
        if let Some(cleanup) = lock(&self.cleanup).take() {
            // The owner receives exactly one job, so its slot is always free.
            let _ = cleanup.try_send(CleanupJob { child, threads });
        }
    }

    /// Whether the child has been reaped and both I/O threads joined.
    pub fn cleaned(&self) -> bool {
        self.cleaned.try_recv() == Err(TryRecvError::Disconnected)
    }
}

impl Drop for Interpreter {
    fn drop(&mut self) {
        self.release();
    }
}

/// Interpreters not yet fully cleaned up, and how many of those are released.
pub fn status() -> (usize, usize) {
    (
        OWNED.load(Ordering::SeqCst),
        CLEANING.load(Ordering::SeqCst),
    )
}

/// Refuses new interpreters until the VM restarts.
pub fn close_admission() {
    DRAINING.store(true, Ordering::SeqCst);
}

pub fn last_spawned_pid() -> u32 {
    LAST_SPAWNED_PID.load(Ordering::Relaxed)
}

/// Mirrors the errors a direct spawn gives for a program that cannot be run.
fn startable(path: &str) -> Result<(), ProcessError> {
    let metadata = std::fs::metadata(path).map_err(|e| io_error(format!("spawn failed: {e}")))?;
    #[cfg(unix)]
    let executable = metadata.permissions().mode() & 0o111 != 0;
    #[cfg(not(unix))]
    let executable = true;

    if metadata.is_file() && executable {
        Ok(())
    } else {
        Err(io_error(format!("spawn failed: {path} is not executable")))
    }
}

/// Every critical section only moves a value, so a poisoned lock still holds
/// usable state, and cleanup must proceed regardless.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

fn spawn_cleanup_owner(
    admission: Admission,
) -> Result<(Sender<CleanupJob>, Receiver<Infallible>), ProcessError> {
    let (jobs, inbox) = bounded::<CleanupJob>(1);
    let (done, cleaned) = bounded::<Infallible>(0);

    // Detached on purpose: it ends by itself once its single job is finished.
    spawn_thread("maude-cleanup", move || {
        // Locals drop in reverse order: counters settle before waiters wake.
        let _done = done;
        let _admission = admission;

        if let Ok(mut job) = inbox.recv() {
            reap(&mut job.child);
            for thread in job.threads {
                let _ = thread.join();
            }
            CLEANING.fetch_sub(1, Ordering::SeqCst);
        }
    })?;

    Ok((jobs, cleaned))
}

/// Polls until the child is gone.
///
/// The BEAM ignores SIGCHLD, so the kernel reaps children by itself. A blocking
/// wait would then return only once *every* child of the VM has exited, which
/// includes its permanent port helper. Polling instead reports an error for a
/// child that is no longer there.
fn reap(child: &mut Child) {
    let mut pause = Duration::from_millis(1);
    while matches!(child.try_wait(), Ok(None)) {
        thread::sleep(pause);
        pause = (pause * 2).min(MAX_REAP_PAUSE);
    }
}

fn spawn_thread(
    name: &'static str,
    body: impl FnOnce() + Send + 'static,
) -> Result<JoinHandle<()>, ProcessError> {
    #[cfg(test)]
    if tests::thread_should_fail(name) {
        return Err(io_error(format!("{name} thread failed: injected")));
    }

    thread::Builder::new()
        .name(name.into())
        .spawn(body)
        .map_err(|e| io_error(format!("{name} thread failed: {e}")))
}

fn read_output(mut output: impl Read, tx: &Sender<ReaderMsg>, cancelled: &Receiver<Infallible>) {
    let mut buf = [0u8; READER_BUF_SIZE];

    loop {
        let (message, last) = match output.read(&mut buf) {
            Ok(0) => (ReaderMsg::Eof, true),
            Ok(n) => (ReaderMsg::Data(buf[..n].to_vec()), false),
            Err(e) => (ReaderMsg::Io(format!("output read failed: {e}")), true),
        };
        let delivered = select! {
            send(tx, message) -> sent => sent.is_ok(),
            recv(cancelled) -> _ => false,
        };
        if last || !delivered {
            return;
        }
    }
}

fn write_commands(mut stdin: ChildStdin, requests: &Receiver<WriteRequest>) {
    while let Ok(request) = requests.recv() {
        if request.deadline.passed() {
            let _ = request.reply.send(Err(ProcessError::Expired));
            continue;
        }
        let result = writeln!(stdin, "{}", request.command)
            .and_then(|()| stdin.flush())
            .map_err(|e| io_error(e.to_string()));
        let failed = result.is_err();
        let _ = request.reply.send(result);
        if failed {
            return;
        }
    }
}

#[cfg(test)]
#[path = "process_tests.rs"]
mod tests;
