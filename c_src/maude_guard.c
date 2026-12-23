/*
 * ExMaude guard
 *
 * Runs one program as the leader of its own process group and ends that whole
 * group when the process that started the guard goes away, however it goes:
 * an orderly stop, a halt, a crash or SIGKILL. It exists because the Erlang VM
 * never signals an operating-system child and a busy Maude never looks at its
 * pipes.
 *
 * Usage:
 *   maude_guard PROGRAM [ARGUMENT...]
 *   maude_guard --lifeline-stderr PROGRAM [ARGUMENT...]
 *
 * The lifeline is a descriptor whose other end only the starting process
 * holds. When every copy of that other end is closed, the starter is gone or
 * wants the program gone, and the guard kills the group at once. The guard
 * never writes to standard output or standard error.
 *
 *   - By default the lifeline is standard input. The guard reads it and
 *     passes every byte on to the program, so the starter's writes complete
 *     even while the program is busy and reads nothing. That matters for an
 *     Erlang port: the VM closes a port's pipe only after its queued output
 *     is written, so a program that stopped reading would hide the close, and
 *     would keep a halting VM waiting. Input the program has not taken is
 *     held in memory up to GUARD_PENDING_LIMIT. Beyond that the guard stops
 *     reading until the program catches up, and only asks whether the
 *     starter's end is still open.
 *   - With --lifeline-stderr the lifeline arrives as descriptor 2, the
 *     program reads the starter's standard input directly and its standard
 *     error is joined to its standard output. Nothing is expected on this
 *     lifeline and anything that arrives is dropped.
 *
 * Standard input at end of file is a starter that is gone: the guard is not a
 * general-purpose wrapper and ends a program whose input ends.
 *
 * The guard exits with the program's exit code, or 128 plus the number of the
 * signal that ended it. It needs no privileges and takes no instructions but
 * its arguments.
 */

#include "maude_child.h"

#include <poll.h>

#define GUARD_USAGE 64
#define GUARD_NO_PARENT 125
#define GUARD_NOT_EXECUTABLE 126
#define GUARD_NOT_FOUND 127

#define GUARD_PENDING_LIMIT ((size_t)64 * 1024 * 1024)
#define GUARD_KEEP ((size_t)1024 * 1024)
#define GUARD_CHUNK 65536
/* A poll() that already sleeps does not always wake for a hang-up behind
 * unread data, so a lifeline that is not being read is looked at again. */
#define GUARD_RECHECK_MS 100

typedef struct {
  char *bytes;
  size_t start;
  size_t length;
  size_t capacity;
} Pending;

static int wake_pipe[2] = {-1, -1};
static volatile sig_atomic_t end_requested = 0;

static void on_child(int sig) {
  int saved = errno;
  char byte = 1;
  (void)sig;
  (void)!write(wake_pipe[1], &byte, 1);
  errno = saved;
}

static void on_end(int sig) {
  end_requested = 1;
  on_child(sig);
}

static void set_flags(int fd, int nonblocking) {
  int flags = fcntl(fd, F_GETFL, 0);
  if (nonblocking && flags >= 0)
    (void)fcntl(fd, F_SETFL,
                (int)((unsigned int)flags | (unsigned int)O_NONBLOCK));
  (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
}

static void install(int sig, void (*handler)(int)) {
  struct sigaction action;
  memset(&action, 0, sizeof(action));
  action.sa_handler = handler;
  /* A program that stops has not exited. */
  action.sa_flags = SA_NOCLDSTOP;
  sigemptyset(&action.sa_mask);
  sigaction(sig, &action, NULL);
}

/* Returns 0, or -1 when memory ran out. */
static int pending_add(Pending *pending, const char *bytes, size_t count) {
  if (pending->start > 0 && pending->length == 0)
    pending->start = 0;

  if (pending->start + pending->length + count > pending->capacity) {
    if (pending->start > 0) {
      memmove(pending->bytes, pending->bytes + pending->start, pending->length);
      pending->start = 0;
    }
    if (pending->length + count > pending->capacity) {
      /* Doubling past the limit would hold twice what is ever kept. */
      size_t most = GUARD_PENDING_LIMIT + GUARD_CHUNK;
      size_t capacity = pending->capacity ? pending->capacity : GUARD_CHUNK;
      while (capacity < pending->length + count)
        capacity *= 2;
      if (capacity > most && pending->length + count <= most)
        capacity = most;
      char *grown = realloc(pending->bytes, capacity);
      if (!grown)
        return -1;
      pending->bytes = grown;
      pending->capacity = capacity;
    }
  }

  memcpy(pending->bytes + pending->start + pending->length, bytes, count);
  pending->length += count;
  return 0;
}

/* Writes what the program will take now. Returns -1 once the program has
 * closed its input. */
static int pending_pass(Pending *pending, int fd) {
  while (pending->length > 0) {
    ssize_t written =
        write(fd, pending->bytes + pending->start, pending->length);
    if (written > 0) {
      pending->start += (size_t)written;
      pending->length -= (size_t)written;
    } else if (written < 0 && errno == EINTR) {
      continue;
    } else if (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      return 0;
    } else {
      return -1;
    }
  }

  /* A burst that has been passed on does not stay in memory. */
  if (pending->capacity > GUARD_KEEP) {
    free(pending->bytes);
    pending->bytes = NULL;
    pending->capacity = 0;
    pending->start = 0;
  }
  return 0;
}

/* Whether everybody who could write to `fd` has closed it. Asked this way
 * because macOS reports a hang-up only for a descriptor it was asked to watch
 * for input. */
static int hung_up(int fd) {
  struct pollfd probe = {fd, POLLIN, 0};
  return poll(&probe, 1, 0) > 0 &&
         ((unsigned int)probe.revents &
          (unsigned int)(POLLHUP | POLLERR | POLLNVAL)) != 0;
}

/* A missing standard descriptor would be reused by the next pipe and then
 * mistaken for the lifeline. */
static void ensure_standard_descriptors(void) {
  for (int fd = 0; fd <= 2; fd++) {
    if (fcntl(fd, F_GETFD) < 0 && errno == EBADF &&
        open("/dev/null", O_RDWR) != fd)
      _exit(GUARD_USAGE);
  }
}

static void drain_wake_pipe(void) {
  char bytes[64];
  while (read(wake_pipe[0], bytes, sizeof(bytes)) > 0) {
  }
}

/* Waits until the starter is gone, an end was requested or the program
 * exited. `relay` is the program's input, or -1 when the program reads the
 * starter's input itself. */
static void watch(pid_t child, int lifeline, int relay) {
  static char chunk[GUARD_CHUNK];
  Pending pending = {NULL, 0, 0, 0};

  for (;;) {
    int reading = relay < 0 || pending.length < GUARD_PENDING_LIMIT;
    struct pollfd waits[3] = {
        {wake_pipe[0], POLLIN, 0},
        {lifeline, reading ? POLLIN : 0, 0},
        {pending.length > 0 ? relay : -1, POLLOUT, 0},
    };

    int ready = poll(waits, 3, reading ? -1 : GUARD_RECHECK_MS);
    drain_wake_pipe();

    if (end_requested || child_exited(child))
      break;
    child_reap_orphans(child);

    /* Input is not read while the limit is reached, so the starter's end is
     * asked about on its own. */
    if (!reading && hung_up(lifeline))
      break;
    if (ready <= 0)
      continue;

    /* Input that arrived before a hang-up is not passed on: nobody is left
     * to read the answer. */
    unsigned int lifeline_events = (unsigned int)waits[1].revents;
    if (lifeline_events & (unsigned int)(POLLHUP | POLLERR | POLLNVAL))
      break;

    if (lifeline_events & (unsigned int)POLLIN) {
      ssize_t count = read(lifeline, chunk, sizeof(chunk));
      if (count == 0)
        break;
      if (count < 0 && errno != EINTR && errno != EAGAIN)
        break;
      if (count > 0 && relay >= 0 &&
          pending_add(&pending, chunk, (size_t)count) < 0)
        break;
    }

    if (relay >= 0 && pending.length > 0 && pending_pass(&pending, relay) < 0) {
      /* The program closed its input. The starter is still watched. */
      close(relay);
      relay = -1;
      pending.length = 0;
    }
  }

  free(pending.bytes);
}

int main(int argc, char **argv) {
  int lifeline = STDIN_FILENO;
  int relay[2] = {-1, -1};
  int first = 1;

  if (argc > 1 && strcmp(argv[1], "--lifeline-stderr") == 0) {
    lifeline = STDERR_FILENO;
    first = 2;
  }

  if (argc <= first)
    return GUARD_USAGE;

  ensure_standard_descriptors();
  child_reset_signals();
  child_close_inherited();

  if (lifeline == STDERR_FILENO) {
    lifeline = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 3);
    if (lifeline < 0 || dup2(STDOUT_FILENO, STDERR_FILENO) < 0)
      return GUARD_USAGE;
  } else {
    if (pipe(relay) < 0)
      return GUARD_USAGE;
    set_flags(relay[0], 0);
    set_flags(relay[1], 1);
  }

  if (pipe(wake_pipe) < 0)
    return GUARD_USAGE;
  set_flags(wake_pipe[0], 1);
  set_flags(wake_pipe[1], 1);

  signal(SIGPIPE, SIG_IGN);
  install(SIGCHLD, on_child);
  install(SIGTERM, on_end);
  install(SIGINT, on_end);
  install(SIGHUP, on_end);

  child_adopt_orphans();

  pid_t self = getpid();
  pid_t child = fork();
  if (child < 0)
    return GUARD_USAGE;

  if (child == 0) {
    if (child_enter_group(self) < 0)
      _exit(GUARD_NO_PARENT);
    if (relay[0] >= 0 && dup2(relay[0], STDIN_FILENO) < 0)
      _exit(GUARD_NOT_EXECUTABLE);
    execv(argv[first], argv + first);
    _exit(errno == ENOENT ? GUARD_NOT_FOUND : GUARD_NOT_EXECUTABLE);
  }

  setpgid(child, child);
  if (relay[0] >= 0)
    close(relay[0]);

  watch(child, lifeline, relay[1]);

  /* The group is killed outright. Maude has no handler in which it could
   * clean up, and it ends its own children only in an orderly exit that no
   * signal reaches. */
  int status = child_finish(child);
  child_sweep_orphans();
  return child_exit_code(status);
}
