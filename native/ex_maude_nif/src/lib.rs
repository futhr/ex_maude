//! ExMaude NIF — Rust-side management of a Maude subprocess.
//!
//! `process` owns the child, its reader and writer threads and their cleanup.
//! `response` frames prompts. Both are independent of the BEAM and tested with
//! `cargo test`; this file only adapts them to NIF calls.
//!
//! Byte-level (not line-level) reads are necessary because Maude emits its
//! `Maude>` prompt **without a trailing newline**, so `read_line` would block
//! forever while waiting for the next byte from the user.
//!
//! Only starting and executing wait on Maude, and those run on the `DirtyIo`
//! scheduler. Every other entry point returns without waiting, so stopping an
//! interpreter works even when all dirty I/O schedulers are occupied.
//!
//! ## Deadlines
//!
//! A call can wait for a dirty scheduler after its caller has given up. The
//! absolute deadline is therefore checked again on entry, before the command
//! is written, and before a response is accepted.
//!
//! ## Ownership
//!
//! The process that starts an interpreter owns it. When that process dies the
//! interpreter is released at once, which also ends a call still in progress.
//! The caller of a command is watched the same way while the command runs.
//!
//! ## Safety
//!
//! NIFs share the BEAM's OS process. A segfault in this crate crashes the
//! entire VM. Rustler wraps every `#[rustler::nif]` body in
//! `std::panic::catch_unwind`, so Rust `panic!`s become Elixir exceptions,
//! but we still avoid `unwrap` as a matter of hygiene.
//!
//! Interpreter threads run code from this library and Rustler registers no
//! unload callback. Never purge the module; replace the VM to upgrade it.

use process::{Deadline, Interpreter, ProcessError};
use response::ReadError;
use rustler::sys::{enif_monotonic_time, ErlNifTimeUnit, ERL_NIF_TIME_ERROR};
use rustler::{Atom, Env, Error, LocalPid, Monitor, NifResult, ResourceArc};
use std::time::Duration;

mod process;
mod response;

mod atoms {
    rustler::atoms! {
        ok,
        expired,
        abandoned,
        caller_lost,
        draining,
        timeout,
        response_too_large,
        eof,
        io_error,
        lock_poisoned,
    }
}

const DEFAULT_MAX_RESPONSE_BYTES: usize = 16 * 1024 * 1024;
const STARTUP_TIMEOUT_MS: u64 = 10_000;

pub struct MaudeProcess(Interpreter);

#[rustler::resource_impl]
impl rustler::Resource for MaudeProcess {
    fn down<'a>(&'a self, _env: Env<'a>, _pid: LocalPid, _monitor: Monitor) {
        self.0.release();
    }
}

/// Probe used by `ExMaude.Backend.available?(:nif)` to detect whether
/// Rustler has populated the native function table.
#[rustler::nif]
fn nif_loaded() -> bool {
    true
}

#[rustler::nif]
fn last_spawned_pid() -> u32 {
    process::last_spawned_pid()
}

/// Start a new Maude subprocess owned by the calling process.
#[rustler::nif(schedule = "DirtyIo")]
fn start(env: Env, maude_path: String) -> NifResult<ResourceArc<MaudeProcess>> {
    start_process(env, &maude_path, None, STARTUP_TIMEOUT_MS, None)
}

#[rustler::nif(schedule = "DirtyIo")]
fn start_with_timeout(
    env: Env,
    maude_path: String,
    startup_timeout_ms: u64,
) -> NifResult<ResourceArc<MaudeProcess>> {
    start_process(env, &maude_path, None, startup_timeout_ms, None)
}

/// Start before an absolute `System.monotonic_time(:millisecond)` deadline.
/// Nothing is spawned when it has already passed.
#[rustler::nif(schedule = "DirtyIo")]
fn start_before(
    env: Env,
    maude_path: String,
    startup_timeout_ms: u64,
    deadline_ms: i64,
) -> NifResult<ResourceArc<MaudeProcess>> {
    let remaining = remaining_until(deadline_ms)?;
    start_process(env, &maude_path, None, startup_timeout_ms, Some(remaining))
}

/// Start behind `maude_guard`, which ends the interpreter and its descendants
/// when this library releases it and when the VM goes away in any other way.
/// `maude_path` has to name the executable itself. `deadline_ms` is as for
/// `start_before`, or `nil`.
#[rustler::nif(schedule = "DirtyIo")]
fn start_guarded(
    env: Env,
    guard_path: String,
    maude_path: String,
    startup_timeout_ms: u64,
    deadline_ms: Option<i64>,
) -> NifResult<ResourceArc<MaudeProcess>> {
    let remaining = deadline_ms.map(remaining_until).transpose()?;
    start_process(
        env,
        &maude_path,
        Some(&guard_path),
        startup_timeout_ms,
        remaining,
    )
}

fn start_process(
    env: Env,
    maude_path: &str,
    guard: Option<&str>,
    timeout_ms: u64,
    remaining: Option<Duration>,
) -> NifResult<ResourceArc<MaudeProcess>> {
    let deadline = Deadline::new(timeout_ms, remaining).map_err(term_error)?;
    let interpreter = Interpreter::spawn(maude_path, guard).map_err(term_error)?;
    let resource = ResourceArc::new(MaudeProcess(interpreter));

    // Watch the owner before the first wait, so its death also ends startup.
    if env.monitor(&resource, &env.pid()).is_none() {
        resource.0.release();
        return Err(io_error("the owning process has exited"));
    }

    if let Err(error) = resource
        .0
        .await_prompt(deadline, DEFAULT_MAX_RESPONSE_BYTES)
    {
        resource.0.release();
        return Err(term_error(error));
    }

    Ok(resource)
}

/// Execute a Maude command, returning everything before the next prompt.
///
/// `timeout_ms` counts from native entry and the default 16 MiB response limit
/// applies. Workers use `execute_before`, which also covers queueing.
#[rustler::nif(schedule = "DirtyIo")]
fn execute_with_timeout(
    process: ResourceArc<MaudeProcess>,
    command: String,
    timeout_ms: u64,
) -> NifResult<String> {
    let deadline = Deadline::new(timeout_ms, None).map_err(term_error)?;
    process
        .0
        .execute(command, deadline, DEFAULT_MAX_RESPONSE_BYTES)
        .map_err(term_error)
}

/// Execute before an absolute `System.monotonic_time(:millisecond)` deadline.
///
/// Returns the native entry time in nanoseconds with the response, so the
/// caller can separate scheduler queueing from execution. `:expired` and
/// `:abandoned` mean the command was never written. After any other error the
/// session is unknown and the Elixir worker replaces it.
///
/// `limits` is `{timeout_ms, deadline_ms, max_response_bytes}`.
///
/// `caller` is watched for the duration of the call. If it dies, the
/// interpreter is released, which ends the wait at once instead of keeping the
/// worker and a dirty scheduler busy until the deadline.
#[rustler::nif(schedule = "DirtyIo")]
fn execute_before(
    env: Env,
    process: ResourceArc<MaudeProcess>,
    caller: LocalPid,
    command: String,
    limits: (u64, i64, u64),
) -> NifResult<(i64, String)> {
    let (timeout_ms, deadline_ms, max_response_bytes) = limits;
    let entered = monotonic_nanos()?;
    let limit = usize::try_from(max_response_bytes)
        .map_err(|_| response_too_large_error(DEFAULT_MAX_RESPONSE_BYTES))?;
    let remaining = remaining_until(deadline_ms)?;
    let deadline = Deadline::new(timeout_ms, Some(remaining)).map_err(term_error)?;

    let Some(watch) = env.monitor(&process, &caller) else {
        return Err(Error::Term(Box::new(atoms::abandoned())));
    };
    let result = process.0.execute(command, deadline, limit);
    if !env.demonitor(&process, &watch) {
        // `down` has run or is about to: whatever came back, nobody is waiting.
        process.0.release();
        return Err(Error::Term(Box::new(atoms::caller_lost())));
    }

    Ok((entered, result.map_err(term_error)?))
}

/// Kill the subprocess and hand it to its cleanup thread without waiting.
/// `cleaned` reports when the child is reaped and its threads are joined.
#[rustler::nif]
fn stop(process: ResourceArc<MaudeProcess>) -> Atom {
    process.0.release();
    atoms::ok()
}

#[rustler::nif]
fn cleaned(process: ResourceArc<MaudeProcess>) -> bool {
    process.0.cleaned()
}

/// `{owned, cleaning}`: interpreters not yet fully cleaned up, and how many of
/// those have been released and are waiting for their cleanup to finish.
#[rustler::nif]
fn cleanup_status() -> (usize, usize) {
    process::status()
}

/// Refuse new interpreters until the VM restarts.
#[rustler::nif]
fn close_admission() -> Atom {
    process::close_admission();
    atoms::ok()
}

#[rustler::nif]
fn child_pid(process: ResourceArc<MaudeProcess>) -> NifResult<u32> {
    process.0.pid().ok_or_else(eof_error)
}

/// Check whether the subprocess is still running.
#[rustler::nif]
fn alive(process: ResourceArc<MaudeProcess>) -> bool {
    process.0.alive()
}

/// The clock behind `System.monotonic_time/1`. Only scheduler threads may read
/// it, so private threads work with a Rust `Instant` derived from it here.
fn monotonic_nanos() -> NifResult<i64> {
    // SAFETY: takes a plain enum and reports misuse through its return value.
    match unsafe { enif_monotonic_time(ErlNifTimeUnit::ERL_NIF_NSEC) } {
        ERL_NIF_TIME_ERROR => Err(io_error("the VM clock is unavailable")),
        now => Ok(now),
    }
}

fn remaining_until(deadline_ms: i64) -> NifResult<Duration> {
    let nanos = i128::from(deadline_ms) * 1_000_000 - i128::from(monotonic_nanos()?);
    if nanos <= 0 {
        return Err(term_error(ProcessError::Expired));
    }
    // Callers take the minimum with their own timeout, so saturating is safe.
    Ok(Duration::from_nanos(
        u64::try_from(nanos).unwrap_or(u64::MAX),
    ))
}

// Errors are returned to Elixir as `{:error, term}` (Rustler's standard
// `Error::Term` wrapping), where `term` is one of:
//
//   * `:expired` - the deadline passed before the command was written
//   * `:abandoned` - the caller was gone before the command was written
//   * `:caller_lost` - the caller died during the command
//   * `:draining` - no new interpreters are accepted
//   * `{:timeout, ms}`
//   * `{:response_too_large, max_response_bytes}`
//   * `:eof`
//   * `{:io_error, msg}`
//   * `{:lock_poisoned, what}`
//
// The wrapper module in `lib/ex_maude/backend/nif.ex` pattern-matches on these.

fn term_error(error: ProcessError) -> Error {
    match error {
        ProcessError::Expired => Error::Term(Box::new(atoms::expired())),
        ProcessError::Draining => Error::Term(Box::new(atoms::draining())),
        ProcessError::Read(ReadError::Timeout(ms)) => timeout_error(ms),
        ProcessError::Read(ReadError::ResponseTooLarge(limit)) => response_too_large_error(limit),
        ProcessError::Read(ReadError::Eof) => eof_error(),
        ProcessError::Read(ReadError::Io(message)) => io_error(message),
        ProcessError::Read(ReadError::LockPoisoned(what)) => poison_error(what),
    }
}

fn timeout_error(ms: u64) -> Error {
    Error::Term(Box::new((atoms::timeout(), ms)))
}

fn response_too_large_error(max_response_bytes: usize) -> Error {
    Error::Term(Box::new((
        atoms::response_too_large(),
        max_response_bytes as u64,
    )))
}

fn eof_error() -> Error {
    Error::Term(Box::new(atoms::eof()))
}

fn io_error(msg: impl Into<String>) -> Error {
    Error::Term(Box::new((atoms::io_error(), msg.into())))
}

fn poison_error(what: &'static str) -> Error {
    Error::Term(Box::new((atoms::lock_poisoned(), what.to_string())))
}

rustler::init!("Elixir.ExMaude.Backend.NIF.Native");
