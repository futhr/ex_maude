/*
 * Drives the real maude_guard binary through the ways its starter can go
 * away. Run as: maude_guard_test PATH_TO_GUARD
 *
 * The same binary doubles as the guarded program: started with an --as-*
 * argument it plays an interpreter that is busy, leaves children behind and
 * so on. Every such process ends itself after a while, whatever the test does.
 */

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define SAFETY_SECONDS 30
#define PROMPT_MS 1000

static const char *guard_path;
static const char *self_path;
static int checks = 0;

typedef struct {
  pid_t pid;
  int commands;
  int output;
  int lifeline;
} Guarded;

static long long now_ms(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return now.tv_sec * 1000LL + now.tv_nsec / 1000000;
}

static void fail(const char *format, ...) {
  va_list arguments;
  va_start(arguments, format);
  fprintf(stderr, "not ok - ");
  vfprintf(stderr, format, arguments);
  fprintf(stderr, "\n");
  va_end(arguments);
  exit(1);
}

static void pass(const char *name) { printf("ok %d - %s\n", ++checks, name); }

static void spin(void) {
  volatile unsigned long counter = 0;
  for (;;)
    counter++;
}

/* A process that is gone, or that only waits to be collected by init. */
static int gone(pid_t pid) {
  while (waitpid(-1, NULL, WNOHANG) > 0) {
  }

  if (kill(pid, 0) < 0 && errno == ESRCH)
    return 1;

#ifdef __linux__
  char path[64];
  char line[256];
  snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
  FILE *stat = fopen(path, "r");
  if (stat == NULL)
    return 1;
  char *read = fgets(line, sizeof(line), stat);
  fclose(stat);
  char *after_name = read == NULL ? NULL : strrchr(line, ')');
  if (after_name == NULL || after_name[1] == '\0' || after_name[2] == 'Z')
    return 1;
#endif

  return 0;
}

static int gone_within(pid_t pid, int timeout_ms) {
  long long deadline = now_ms() + timeout_ms;
  while (!gone(pid)) {
    if (now_ms() >= deadline)
      return 0;
    usleep(2000);
  }
  return 1;
}

static void cloexec(int fd) { fcntl(fd, F_SETFD, FD_CLOEXEC); }

static Guarded start(const char *role, int lifeline_stderr, int stray) {
  int commands[2], output[2], lifeline[2] = {-1, -1};
  Guarded guarded;

  if (pipe(commands) < 0 || pipe(output) < 0)
    fail("pipe: %s", strerror(errno));
  if (lifeline_stderr && pipe(lifeline) < 0)
    fail("pipe: %s", strerror(errno));

  pid_t pid = fork();
  if (pid < 0)
    fail("fork: %s", strerror(errno));

  if (pid == 0) {
    dup2(commands[0], STDIN_FILENO);
    dup2(output[1], STDOUT_FILENO);
    dup2(lifeline_stderr ? lifeline[0] : output[1], STDERR_FILENO);
    close(commands[0]);
    close(commands[1]);
    close(output[0]);
    close(output[1]);
    if (lifeline_stderr) {
      close(lifeline[0]);
      close(lifeline[1]);
    }
    /* `stray` stays open on purpose: the guard has to close it. */
    (void)stray;

    if (lifeline_stderr)
      execl(guard_path, guard_path, "--lifeline-stderr", self_path, role,
            (char *)NULL);
    else
      execl(guard_path, guard_path, self_path, role, (char *)NULL);
    _exit(99);
  }

  close(commands[0]);
  close(output[1]);
  cloexec(commands[1]);
  cloexec(output[0]);
  if (lifeline_stderr) {
    close(lifeline[0]);
    cloexec(lifeline[1]);
  }

  guarded.pid = pid;
  guarded.commands = commands[1];
  guarded.output = output[0];
  guarded.lifeline = lifeline[1];
  return guarded;
}

/* Reads one line of at most `size - 1` bytes from the program. */
static void read_line(int fd, char *line, size_t size) {
  size_t length = 0;
  long long deadline = now_ms() + 5000;

  while (length + 1 < size) {
    struct pollfd wait = {fd, POLLIN, 0};
    if (now_ms() >= deadline || poll(&wait, 1, 100) < 0)
      break;
    if (wait.revents == 0)
      continue;
    ssize_t count = read(fd, line + length, 1);
    if (count <= 0 || line[length] == '\n')
      break;
    length += (size_t)count;
  }
  line[length] = '\0';
}

static int exit_code_within(pid_t pid, int timeout_ms) {
  long long deadline = now_ms() + timeout_ms;
  int status;

  for (;;) {
    pid_t result = waitpid(pid, &status, WNOHANG);
    if (result == pid)
      break;
    if (result < 0 || now_ms() >= deadline)
      return -1;
    usleep(2000);
  }

  if (WIFEXITED(status))
    return WEXITSTATUS(status);
  return 1000 + WTERMSIG(status);
}

static void finish(Guarded *guarded) {
  if (guarded->commands >= 0)
    close(guarded->commands);
  if (guarded->lifeline >= 0)
    close(guarded->lifeline);
  close(guarded->output);
}

/* --- checks ------------------------------------------------------------- */

static void test_hangup_with_unread_commands(void) {
  int stray[2];
  if (pipe(stray) < 0)
    fail("pipe: %s", strerror(errno));

  Guarded guarded = start("--as-tree", 0, stray[1]);
  close(stray[1]);

  char line[128];
  int program, grandchild;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &grandchild) != 2)
    fail("no pids from the busy program: '%s'", line);

  /* Neither the guard nor the program may hold a descriptor of the starter. */
  struct pollfd stray_end = {stray[0], POLLIN, 0};
  char byte;
  if (poll(&stray_end, 1, PROMPT_MS) <= 0 || read(stray[0], &byte, 1) != 0)
    fail("an inherited descriptor is still held open");
  close(stray[0]);
  pass("inherited descriptors are closed");

  const char command[] = "reduce in NAT : 1 + 1 .\n";
  if (write(guarded.commands, command, sizeof(command) - 1) < 0)
    fail("write: %s", strerror(errno));
  usleep(100000);
  if (gone(program) || gone(grandchild) || gone(guarded.pid))
    fail("the busy tree ended before its starter went away");

  long long closed = now_ms();
  close(guarded.commands);
  guarded.commands = -1;

  int code = exit_code_within(guarded.pid, PROMPT_MS);
  if (code != 128 + SIGKILL)
    fail("guard ended with %d after the hang-up", code);
  if (!gone_within(program, PROMPT_MS) || !gone_within(grandchild, PROMPT_MS))
    fail("a busy process outlived the hang-up");
  printf("# busy tree gone %lld ms after the hang-up\n", now_ms() - closed);
  finish(&guarded);
  pass("a hang-up with unread commands ends the busy tree");
}

/* Writes `size` bytes of filler, ended by `last` when it is not 0, without
 * ever blocking for longer than `timeout_ms` in total. */
static int written_within(int fd, size_t size, char last, int timeout_ms) {
  static char block[65536];
  long long deadline = now_ms() + timeout_ms;
  size_t total = size + (last ? 1 : 0);
  size_t done = 0;

  memset(block, 'x', sizeof(block));
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
  while (done < total && now_ms() < deadline) {
    size_t want = size - done < sizeof(block) ? size - done : sizeof(block);
    ssize_t count = done < size ? write(fd, block, want) : write(fd, &last, 1);
    if (count > 0)
      done += (size_t)count;
    else if (count < 0 && errno != EAGAIN && errno != EINTR)
      return 0;
    else
      usleep(1000);
  }
  return done == total;
}

static void test_input_is_taken_from_a_busy_program(void) {
  Guarded guarded = start("--as-tree", 0, -1);
  char line[128];
  int program, grandchild;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &grandchild) != 2)
    fail("no pids from the busy program: '%s'", line);

  /* Far more than a pipe holds, to a program that reads nothing. */
  if (!written_within(guarded.commands, 4 * 1024 * 1024, 0, PROMPT_MS))
    fail("the starter's writes waited for a program that reads nothing");
  if (gone(program) || gone(guarded.pid))
    fail("the busy tree ended while its starter was writing");

  close(guarded.commands);
  guarded.commands = -1;
  if (exit_code_within(guarded.pid, PROMPT_MS) != 128 + SIGKILL ||
      !gone_within(program, PROMPT_MS) || !gone_within(grandchild, PROMPT_MS))
    fail("a busy tree with held input outlived the hang-up");
  finish(&guarded);
  pass("input is taken from the starter while the program reads nothing");
}

/* Writes filler until nothing more is taken for `quiet_ms`, or `most` bytes
 * are written. Returns the number of bytes taken. */
static size_t fill(int fd, size_t most, int quiet_ms) {
  static char block[65536];
  long long last_progress = now_ms();
  size_t done = 0;

  memset(block, 'x', sizeof(block));
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
  while (done < most && now_ms() - last_progress < quiet_ms) {
    size_t want = most - done < sizeof(block) ? most - done : sizeof(block);
    ssize_t count = write(fd, block, want);
    if (count > 0) {
      done += (size_t)count;
      last_progress = now_ms();
    } else if (count < 0 && errno != EAGAIN && errno != EINTR) {
      break;
    } else {
      usleep(1000);
    }
  }
  return done;
}

static void test_hangup_past_the_input_limit(void) {
  const size_t mib = 1024 * 1024;
  Guarded guarded = start("--as-tree", 0, -1);
  char line[128];
  int program, grandchild;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &grandchild) != 2)
    fail("no pids from the busy program: '%s'", line);

  /* More than the guard keeps, to a program that reads nothing. */
  size_t taken = fill(guarded.commands, 96 * mib, 500);
  if (taken < 64 * mib || taken >= 96 * mib)
    fail("the guard took %zu bytes instead of about its limit", taken);
  if (gone(program) || gone(guarded.pid))
    fail("the busy tree ended while its starter was still there");

  close(guarded.commands);
  guarded.commands = -1;
  if (exit_code_within(guarded.pid, PROMPT_MS) != 128 + SIGKILL ||
      !gone_within(program, PROMPT_MS) || !gone_within(grandchild, PROMPT_MS))
    fail("a tree with more input pending than is kept outlived the hang-up");
  finish(&guarded);
  pass("a hang-up is seen while input is held back at the limit");
}

static void test_input_reaches_the_program(void) {
  Guarded guarded = start("--as-counter", 0, -1);
  char line[64];
  long counted = 0;

  if (!written_within(guarded.commands, 1024 * 1024, '\n', PROMPT_MS))
    fail("the starter could not write its input");
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "counted %ld", &counted) != 1 || counted != 1024 * 1024)
    fail("the program received '%s' instead of every byte", line);
  finish(&guarded);
  pass("every byte of input reaches the program in order");
}

static void test_exit_is_mirrored(void) {
  Guarded guarded = start("--as-leaver", 0, -1);
  char line[128];
  int program, leftover;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &leftover) != 2)
    fail("no pids from the leaving program: '%s'", line);

  int code = exit_code_within(guarded.pid, PROMPT_MS);
  if (code != 7)
    fail("guard ended with %d, the program with 7", code);
  if (!gone_within(leftover, PROMPT_MS))
    fail("a process the program left behind is still running");
  finish(&guarded);
  pass("the program's exit code is kept and its leftovers are ended");
}

static void test_signal_is_mirrored(void) {
  Guarded guarded = start("--as-signalled", 0, -1);
  int code = exit_code_within(guarded.pid, PROMPT_MS);
  if (code != 128 + SIGUSR1)
    fail("guard ended with %d after the program died of SIGUSR1", code);
  finish(&guarded);
  pass("a program ended by a signal is reported as 128 plus the signal");
}

static void test_missing_program(void) {
  /* An open lifeline: this driver's own standard input may be at its end. */
  int commands[2];
  if (pipe(commands) < 0)
    fail("pipe: %s", strerror(errno));

  pid_t pid = fork();
  if (pid == 0) {
    dup2(commands[0], STDIN_FILENO);
    close(commands[0]);
    close(commands[1]);
    execl(guard_path, guard_path, "/nonexistent/maude", (char *)NULL);
    _exit(99);
  }
  close(commands[0]);
  int code = exit_code_within(pid, PROMPT_MS);
  close(commands[1]);
  if (code != 127)
    fail("guard ended with %d for a missing program", code);
  pass("a missing program is reported as 127");
}

static void test_ended_input(void) {
  /* Standard input that is already at its end is a starter that is gone. */
  int output[2];
  if (pipe(output) < 0)
    fail("pipe: %s", strerror(errno));

  pid_t pid = fork();
  if (pid == 0) {
    int null = open("/dev/null", O_RDONLY);
    dup2(null, STDIN_FILENO);
    dup2(output[1], STDOUT_FILENO);
    close(output[0]);
    close(output[1]);
    execl(guard_path, guard_path, self_path, "--as-tree", (char *)NULL);
    _exit(99);
  }
  close(output[1]);
  if (exit_code_within(pid, PROMPT_MS) != 128 + SIGKILL)
    fail("a program whose input had ended was left running");

  /* Its output closes once the program and its child are gone. */
  struct pollfd end = {output[0], POLLIN, 0};
  char bytes[128];
  long long deadline = now_ms() + PROMPT_MS;
  for (;;) {
    if (poll(&end, 1, (int)(deadline - now_ms())) <= 0 || now_ms() >= deadline)
      fail("a process of the ended program still holds its output");
    if (read(output[0], bytes, sizeof(bytes)) == 0)
      break;
  }
  close(output[0]);
  pass("a program whose input has already ended is not left running");
}

static void test_lifeline_on_stderr(void) {
  Guarded guarded = start("--as-talker", 1, -1);
  char first[64], second[64], third[64];
  int program;
  read_line(guarded.output, first, sizeof(first));
  read_line(guarded.output, second, sizeof(second));
  read_line(guarded.output, third, sizeof(third));
  if (sscanf(first, "pid %d", &program) != 1 || strcmp(second, "to-output") ||
      strcmp(third, "to-error"))
    fail("unexpected output: '%s' '%s' '%s'", first, second, third);

  /* Standard input is not the lifeline here. */
  close(guarded.commands);
  guarded.commands = -1;
  usleep(200000);
  if (gone(program) || gone(guarded.pid))
    fail("closing standard input ended a program with a separate lifeline");

  close(guarded.lifeline);
  guarded.lifeline = -1;
  int code = exit_code_within(guarded.pid, PROMPT_MS);
  if (code != 128 + SIGKILL || !gone_within(program, PROMPT_MS))
    fail("closing the lifeline left the program running (guard %d)", code);
  finish(&guarded);
  pass("a separate lifeline ends the program and joins its error output");
}

static void test_stopped_program(void) {
  Guarded guarded = start("--as-stopper", 0, -1);
  char line[64];
  int program;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pid %d", &program) != 1)
    fail("no pid from the stopping program: '%s'", line);

  usleep(300000);
  if (gone(program) || gone(guarded.pid))
    fail("a program that only stopped was treated as exited");

  close(guarded.commands);
  guarded.commands = -1;
  if (exit_code_within(guarded.pid, PROMPT_MS) != 128 + SIGKILL ||
      !gone_within(program, PROMPT_MS))
    fail("a stopped program outlived the hang-up");
  finish(&guarded);
  pass("a stopped program is kept until the hang-up and then ended");
}

static void test_termination_request(void) {
  Guarded guarded = start("--as-tree", 0, -1);
  char line[128];
  int program, grandchild;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &grandchild) != 2)
    fail("no pids from the busy program: '%s'", line);

  kill(guarded.pid, SIGTERM);
  int code = exit_code_within(guarded.pid, PROMPT_MS);
  if (code != 128 + SIGKILL)
    fail("guard ended with %d after SIGTERM", code);
  if (!gone_within(program, PROMPT_MS) || !gone_within(grandchild, PROMPT_MS))
    fail("SIGTERM to the guard left the tree running");
  finish(&guarded);
  pass("SIGTERM to the guard ends the tree");
}

static void test_killed_guard(void) {
  Guarded guarded = start("--as-tree", 0, -1);
  char line[128];
  int program, grandchild;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &grandchild) != 2)
    fail("no pids from the busy program: '%s'", line);

  kill(guarded.pid, SIGKILL);
  (void)exit_code_within(guarded.pid, PROMPT_MS);

#ifdef __linux__
  if (!gone_within(program, PROMPT_MS))
    fail("the program outlived a killed guard");
  pass("a killed guard takes the program with it");
#else
  if (gone_within(program, 300))
    fail("unexpected: the program ended with a killed guard");
  printf("# no parent-death signal here: a killed guard leaves the program\n");
  kill(program, SIGKILL);
#endif

  kill(grandchild, SIGKILL);
  finish(&guarded);
}

static void test_escaped_descendant(void) {
  Guarded guarded = start("--as-escaper", 0, -1);
  char line[128];
  int program, escaped;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &escaped) != 2)
    fail("no pids from the escaping program: '%s'", line);

  close(guarded.commands);
  guarded.commands = -1;
  if (exit_code_within(guarded.pid, PROMPT_MS) != 128 + SIGKILL ||
      !gone_within(program, PROMPT_MS))
    fail("the escaping program outlived the hang-up");

#ifdef __linux__
  if (!gone_within(escaped, PROMPT_MS))
    fail("a descendant in its own session outlived the guard");
  pass("a descendant that left the group is adopted and ended");
#else
  if (gone_within(escaped, 300))
    fail("unexpected: the escaped descendant ended");
  printf("# no child subreaper here: a descendant in its own session stays\n");
  kill(escaped, SIGKILL);
#endif

  finish(&guarded);
}

static void test_exited_orphans(void) {
#ifdef __linux__
  Guarded guarded = start("--as-orphaner", 0, -1);
  char line[128];
  int program, orphan;
  read_line(guarded.output, line, sizeof(line));
  if (sscanf(line, "pids %d %d", &program, &orphan) != 2)
    fail("no pids from the orphaning program: '%s'", line);

  /* The orphan exits on its own while the program runs on. Until the guard
   * collects it, it still answers a signal. */
  long long deadline = now_ms() + PROMPT_MS;
  while (kill(orphan, 0) == 0 && now_ms() < deadline)
    usleep(2000);
  if (kill(orphan, 0) == 0)
    fail("an adopted process that exited was not collected");
  if (gone(program) || gone(guarded.pid))
    fail("collecting an orphan ended the program");

  close(guarded.commands);
  guarded.commands = -1;
  if (exit_code_within(guarded.pid, PROMPT_MS) != 128 + SIGKILL)
    fail("the orphaning program outlived the hang-up");
  finish(&guarded);
  pass("adopted processes that exit are collected while the program runs");
#endif
}

/* --- the guarded program ------------------------------------------------ */

static void say(const char *format, ...) {
  char line[128];
  va_list arguments;
  va_start(arguments, format);
  int length = vsnprintf(line, sizeof(line), format, arguments);
  va_end(arguments);
  if (write(STDOUT_FILENO, line, (size_t)length) < 0)
    _exit(98);
}

static int play(const char *role) {
  alarm(SAFETY_SECONDS);

  if (strcmp(role, "--as-tree") == 0) {
    signal(SIGTERM, SIG_IGN);
    pid_t grandchild = fork();
    if (grandchild == 0) {
      alarm(SAFETY_SECONDS);
      spin();
    }
    for (int fd = 3; fd < 256; fd++) {
      if (fcntl(fd, F_GETFD) >= 0)
        _exit(97);
    }
    say("pids %d %d\n", (int)getpid(), (int)grandchild);
    spin();
  }

  if (strcmp(role, "--as-leaver") == 0) {
    pid_t leftover = fork();
    if (leftover == 0) {
      alarm(SAFETY_SECONDS);
      spin();
    }
    say("pids %d %d\n", (int)getpid(), (int)leftover);
    return 7;
  }

  if (strcmp(role, "--as-signalled") == 0) {
    signal(SIGUSR1, SIG_DFL);
    raise(SIGUSR1);
    return 1;
  }

  if (strcmp(role, "--as-talker") == 0) {
    const char error[] = "to-error\n";
    say("pid %d\n", (int)getpid());
    say("to-output\n");
    if (write(STDERR_FILENO, error, sizeof(error) - 1) < 0)
      return 98;
    spin();
  }

  if (strcmp(role, "--as-counter") == 0) {
    /* Counts the bytes of one line and checks that none was changed. */
    char block[4096];
    long counted = 0;
    for (;;) {
      ssize_t count = read(STDIN_FILENO, block, sizeof(block));
      if (count <= 0)
        return 3;
      for (ssize_t at = 0; at < count; at++) {
        if (block[at] == '\n') {
          say("counted %ld\n", counted);
          spin();
        }
        if (block[at] != 'x')
          return 4;
        counted++;
      }
    }
  }

  if (strcmp(role, "--as-stopper") == 0) {
    say("pid %d\n", (int)getpid());
    raise(SIGSTOP);
    spin();
  }

  if (strcmp(role, "--as-escaper") == 0) {
    int report[2];
    if (pipe(report) < 0)
      return 98;
    pid_t middle = fork();
    if (middle == 0) {
      setsid();
      pid_t escaped = fork();
      if (escaped == 0) {
        alarm(SAFETY_SECONDS);
        close(report[1]);
        spin();
      }
      if (write(report[1], &escaped, sizeof(escaped)) < 0)
        _exit(98);
      _exit(0);
    }
    pid_t escaped = 0;
    close(report[1]);
    if (read(report[0], &escaped, sizeof(escaped)) != (ssize_t)sizeof(escaped))
      return 98;
    waitpid(middle, NULL, 0);
    say("pids %d %d\n", (int)getpid(), (int)escaped);
    spin();
  }

  if (strcmp(role, "--as-orphaner") == 0) {
    int report[2];
    if (pipe(report) < 0)
      return 98;
    pid_t middle = fork();
    if (middle == 0) {
      pid_t orphan = fork();
      if (orphan == 0) {
        close(report[1]);
        usleep(100000);
        _exit(0);
      }
      if (write(report[1], &orphan, sizeof(orphan)) < 0)
        _exit(98);
      _exit(0);
    }
    pid_t orphan = 0;
    close(report[1]);
    if (read(report[0], &orphan, sizeof(orphan)) != (ssize_t)sizeof(orphan))
      return 98;
    waitpid(middle, NULL, 0);
    say("pids %d %d\n", (int)getpid(), (int)orphan);
    spin();
  }

  return 96;
}

int main(int argc, char **argv) {
  if (argc == 2 && strncmp(argv[1], "--as-", 5) == 0)
    return play(argv[1]);

  if (argc != 2) {
    fprintf(stderr, "usage: %s PATH_TO_GUARD\n", argv[0]);
    return 2;
  }

  guard_path = argv[1];
  self_path = argv[0];
  signal(SIGPIPE, SIG_IGN);
  alarm(2 * SAFETY_SECONDS);

  test_hangup_with_unread_commands();
  test_input_is_taken_from_a_busy_program();
  test_hangup_past_the_input_limit();
  test_input_reaches_the_program();
  test_exit_is_mirrored();
  test_signal_is_mirrored();
  test_missing_program();
  test_ended_input();
  test_lifeline_on_stderr();
  test_stopped_program();
  test_termination_request();
  test_killed_guard();
  test_escaped_descendant();
  test_exited_orphans();

  printf("maude_guard: %d checks passed\n", checks);
  return 0;
}
