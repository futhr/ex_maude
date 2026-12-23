/*
 * Ownership of one child process group, shared by maude_guard and
 * maude_bridge.
 *
 * The Erlang VM never signals an operating-system child: on every exit path it
 * only closes its pipes. A Maude interpreter that is rewriting looks at neither
 * its pipes nor its parent, so it can only be ended by a process that outlives
 * the VM. These helpers are the rules that process follows:
 *
 *   - The child leads a process group that its parent created.
 *   - Only that parent signals, and only that group, and only while it still
 *     holds the leader unreaped. POSIX does not reuse a process id while a
 *     group with that id exists, so the signal cannot reach a stranger.
 *   - The parent has one thread. On Linux that makes the parent-death signal
 *     exact, and it lets the parent adopt and end descendants that left the
 *     group.
 */

#ifndef MAUDE_CHILD_H
#define MAUDE_CHILD_H

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <sys/prctl.h>
#include <sys/syscall.h>
#endif

#define CHILD_FD_BATCH 256

/* Each program uses its own subset of these helpers. */
#define CHILD_HELPER __attribute__((unused)) static

CHILD_HELPER int64_t child_now_ms(void) {
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) < 0)
    return -1;
  return ((int64_t)now.tv_sec * 1000) + (now.tv_nsec / 1000000);
}

/* A port program inherits blocked and ignored signals from the VM. A parent
 * that wants to hold its child as a zombie needs the default SIGCHLD. */
CHILD_HELPER void child_reset_signals(void) {
  sigset_t none;
  sigemptyset(&none);
  sigprocmask(SIG_SETMASK, &none, NULL);
  signal(SIGCHLD, SIG_DFL);
}

/* Closes every descriptor above 2.
 *
 * A process started from inside the VM inherits the VM's ends of every port
 * pipe and its sockets. While it holds them, no other child of that VM sees
 * end-of-file when the VM dies. */
CHILD_HELPER void child_close_inherited(void) {
#if defined(__linux__) && defined(SYS_close_range)
  if (syscall(SYS_close_range, 3U, ~0U, 0U) == 0)
    return;
#endif

  DIR *open_files = opendir("/dev/fd");
  if (open_files != NULL) {
    int listing = dirfd(open_files);

    /* Closing changes the listing, so collect a batch, close it and rescan. */
    for (int pass = 0; pass < 4096; pass++) {
      int batch[CHILD_FD_BATCH];
      int count = 0;
      struct dirent *entry;

      rewinddir(open_files);
      while (count < CHILD_FD_BATCH && (entry = readdir(open_files)) != NULL) {
        char *end;
        long fd = strtol(entry->d_name, &end, 10);
        if (*end == '\0' && end != entry->d_name && fd > 2 && fd != listing)
          batch[count++] = (int)fd;
      }

      if (count == 0)
        break;
      for (int index = 0; index < count; index++)
        close(batch[index]);
    }

    closedir(open_files);
    return;
  }

  long limit = sysconf(_SC_OPEN_MAX);
  if (limit < 0 || limit > 65536)
    limit = 65536;
  for (int fd = 3; fd < limit; fd++)
    close(fd);
}

/* Runs in the forked child before exec. The parent repeats the setpgid call,
 * so the group exists whichever side runs first. Returns -1 when the parent
 * is already gone. */
CHILD_HELPER int child_enter_group(pid_t parent) {
  sigset_t none;

  setpgid(0, 0);

#ifdef __linux__
  /* Ends the interpreter if its parent is killed outright. The signal follows
   * the thread that forked, which is the parent's only thread. */
  prctl(PR_SET_PDEATHSIG, SIGKILL);
  if (getppid() != parent)
    return -1;
#else
  (void)parent;
#endif

  sigemptyset(&none);
  sigprocmask(SIG_SETMASK, &none, NULL);
  signal(SIGPIPE, SIG_DFL);
  signal(SIGCHLD, SIG_DFL);
  return 0;
}

/* Whether the group leader has exited. It stays unreaped, so its group id
 * stays reserved. */
CHILD_HELPER int child_exited(pid_t pid) {
  siginfo_t info;
  memset(&info, 0, sizeof(info));

  if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) != 0)
    return errno == ECHILD;

  /* macOS also reports a child that has only stopped, although nothing but
   * exits was asked for. A stopped interpreter is still there. */
  return info.si_pid == pid &&
         (info.si_code == CLD_EXITED || info.si_code == CLD_KILLED ||
          info.si_code == CLD_DUMPED);
}

CHILD_HELPER int child_await_exit(pid_t pid, int timeout_ms) {
  int64_t deadline = child_now_ms() + timeout_ms;

  while (!child_exited(pid)) {
    if (child_now_ms() >= deadline)
      return 0;
    usleep(2000);
  }
  return 1;
}

/* Valid only while the leader is unreaped. A group that holds nothing but the
 * dead leader answers EPERM, and an empty one ESRCH; neither is an error. */
CHILD_HELPER void child_signal_group(pid_t pid, int sig) {
  if (pid > 1)
    (void)kill(-pid, sig);
}

/* Kills whatever is left of the group, then collects the leader. Returns the
 * wait status, or -1 when there was nothing to collect. */
CHILD_HELPER int child_finish(pid_t pid) {
  int status = -1;

  child_signal_group(pid, SIGKILL);
  while (waitpid(pid, &status, 0) < 0) {
    if (errno != EINTR)
      return -1;
  }
  return status;
}

/* The exit code a shell would report for this wait status. */
CHILD_HELPER int child_exit_code(int status) {
  if (status < 0)
    return 1;
  if (WIFEXITED(status))
    return WEXITSTATUS(status);
  if (WIFSIGNALED(status))
    return 128 + WTERMSIG(status);
  return 1;
}

#ifdef __linux__

/* Descendants that leave the group are reparented to this process instead of
 * to init once their own parent dies. */
CHILD_HELPER void child_adopt_orphans(void) {
  prctl(PR_SET_CHILD_SUBREAPER, 1);
}

CHILD_HELPER pid_t child_parent_of(pid_t pid) {
  char path[64];
  char line[512];
  int parent = -1;

  snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
  FILE *stat = fopen(path, "r");
  if (stat == NULL)
    return -1;

  /* The command name may hold spaces and brackets; the fields after the last
   * closing bracket are the state and the parent. */
  if (fgets(line, sizeof(line), stat) != NULL) {
    char *after_name = strrchr(line, ')');
    char state;
    if (after_name == NULL ||
        sscanf(after_name + 1, " %c %d", &state, &parent) != 2)
      parent = -1;
  }

  fclose(stat);
  return (pid_t)parent;
}

/* Kills and collects every process that was reparented to this one. A child
 * stays a zombie until it is collected here, so its id cannot be reused
 * between the listing and the signal. */
/* Whether the kernel knows `pid` as a child of this process. */
CHILD_HELPER int child_is_own(pid_t pid) {
  siginfo_t info;
  memset(&info, 0, sizeof(info));
  return waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0;
}

/* Collects adopted descendants that have exited, so that a long-lived
 * program which keeps orphaning processes does not fill the process table.
 * The leader is left alone: its id stays reserved until its group has been
 * signalled. */
CHILD_HELPER void child_reap_orphans(pid_t leader) {
  for (;;) {
    siginfo_t info;
    memset(&info, 0, sizeof(info));
    if (waitid(P_ALL, 0, &info, WEXITED | WNOHANG | WNOWAIT) != 0 ||
        info.si_pid == 0 || info.si_pid == leader)
      return;
    if (waitpid(info.si_pid, NULL, WNOHANG) <= 0)
      return;
  }
}

CHILD_HELPER void child_sweep_orphans(void) {
  pid_t self = getpid();

  for (int round = 0; round < 64; round++) {
    DIR *processes = opendir("/proc");
    int found = 0;
    struct dirent *entry;

    if (processes == NULL)
      return;

    while ((entry = readdir(processes)) != NULL) {
      char *end;
      long pid = strtol(entry->d_name, &end, 10);
      if (*end != '\0' || end == entry->d_name || pid <= 1)
        continue;
      /* The process table may describe another pid namespace, where the
       * number means a stranger here. Only the kernel knows whose child it
       * is, and one that cannot be signalled is not waited for. */
      if (child_parent_of((pid_t)pid) == self && child_is_own((pid_t)pid) &&
          kill((pid_t)pid, SIGKILL) == 0)
        found++;
    }
    closedir(processes);

    if (found == 0)
      return;

    /* Their own children are reparented here as they die; the next round
     * finds those. */
    for (int collected = 0; collected < found; collected++) {
      if (waitpid(-1, NULL, 0) < 0 && errno != EINTR)
        break;
    }
  }
}

#else

CHILD_HELPER void child_adopt_orphans(void) {}
CHILD_HELPER void child_reap_orphans(pid_t leader) { (void)leader; }
CHILD_HELPER void child_sweep_orphans(void) {}

#endif

#endif
