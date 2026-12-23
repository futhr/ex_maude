/* Exercise the actual bridge reader, including its incremental scan offset. */
#define EX_MAUDE_TEST
#define main maude_bridge_main
#include "maude_bridge.c"
#undef main
#include <assert.h>

static void test_bridge_node_name(void) {
  ei_cnode ec;
  assert(ei_init() == 0);
  assert(init_bridge_node(&ec, "bridge", "vm@127.0.0.1", "test") == 0);
  assert(strcmp(ei_thisnodename(&ec), "bridge@127.0.0.1") == 0);
  assert(strcmp(ei_thishostname(&ec), "127.0.0.1") == 0);
  assert(strcmp(ei_thisalivename(&ec), "bridge") == 0);
  assert(init_bridge_node(&ec, "bridge", "vm", "test") < 0);
  assert(init_bridge_node(&ec, "bridge", "vm@", "test") < 0);

  char long_node[MAXATOMLEN];
  memset(long_node, 'a', sizeof(long_node));
  long_node[1] = '@';
  long_node[sizeof(long_node) - 1] = '\0';
  assert(init_bridge_node(&ec, "bridge", long_node, "test") < 0);
}

static void test_fragmented_prompt(void) {
  char output[] = "payload Maude> marker\nMaude> ";
  const size_t length = strlen(output);
  for (size_t split = 0; split < length; split++) {
    assert(find_prompt_boundary(output, split, 0) == NULL);
    size_t start = split >= PROMPT_LEN ? split - PROMPT_LEN + 1 : 0;
    assert(find_prompt_boundary(output, length, start) == output + 22);
  }
}

static void test_linear_response_scan(void) {
  int descriptors[2];
  assert(pipe(descriptors) == 0);
  pid_t writer = fork();
  assert(writer >= 0);
  if (writer == 0) {
    close(descriptors[0]);
    char chunk[4096];
    memset(chunk, 'x', sizeof(chunk));
    for (int index = 0; index < 32; index++)
      assert(write(descriptors[1], chunk, sizeof(chunk)) ==
             (ssize_t)sizeof(chunk));
    assert(write(descriptors[1], "\nMaude> ", 8) == 8);
    close(descriptors[1]);
    _exit(0);
  }

  close(descriptors[1]);
  /* The Linux wait loop reaps exited children other than the interpreter. */
  maude.pid = writer;
  maude.stdout_fd = descriptors[0];
  size_t size = 128 * 1024;
  size_t capacity = 0;
  char *output = NULL;
  scanned_windows = 0;
  int length = read_until_prompt(&output, &capacity, 1000, size + 1);
  assert(length == (int)size);
  for (size_t index = 0; index < size; index++)
    assert(output[index] == 'x');
  assert(scanned_windows < size * 2);
  free(output);
  close(descriptors[0]);
  int status;
  assert(waitpid(writer, &status, 0) == writer);
  assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
  maude.pid = 0;
}

static void forget_controller(void) {
  running = 1;
  controller_lost = 0;
  lifeline_fd = -1;
  dist_fd = -1;
}

static void test_closed_port_ends_a_wait(void) {
  int port[2], interpreter[2];
  assert(pipe(port) == 0 && pipe(interpreter) == 0);
  lifeline_fd = port[0];

  /* Bytes after the cookie are dropped and do not end anything. */
  assert(write(port[1], "x", 1) == 1);
  assert(wait_event(interpreter[0], POLLIN, monotonic_ms() + 100) ==
         WAIT_TIMEOUT);
  assert(running && !controller_lost);

  /* An empty pipe without a writer is a bare hang-up on Linux and readable
   * elsewhere. Either way it outranks output that is ready. */
  assert(write(interpreter[1], "Maude> ", 7) == 7);
  close(port[1]);
  int64_t started = monotonic_ms();
  assert(wait_event(interpreter[0], POLLIN, started + 5000) == WAIT_LOST);
  assert(monotonic_ms() - started < 1000);
  assert(!running && controller_lost);

  close(port[0]);
  close(interpreter[0]);
  close(interpreter[1]);
  forget_controller();
}

static void test_closed_port_abandons_a_command(void) {
  int port[2], interpreter[2];
  assert(pipe(port) == 0 && pipe(interpreter) == 0);
  lifeline_fd = port[0];
  maude.stdout_fd = interpreter[0];

  pid_t closer = fork();
  assert(closer >= 0);
  if (closer == 0) {
    close(port[0]);
    usleep(100000);
    _exit(0); /* closes the last write end of the port */
  }
  close(port[1]);
  maude.pid = closer;

  size_t capacity = 0;
  char *output = NULL;
  int64_t started = monotonic_ms();
  assert(read_until_prompt(&output, &capacity, 5000, 1024) == READ_ABANDONED);
  assert(monotonic_ms() - started < 1000);
  free(output);

  assert(waitpid(closer, NULL, 0) == closer);
  maude.pid = 0;
  close(port[0]);
  close(interpreter[0]);
  close(interpreter[1]);
  forget_controller();
}

static void test_closed_distribution_ends_a_wait(void) {
  int sockets[2], interpreter[2];
  assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
  assert(pipe(interpreter) == 0);
  dist_fd = sockets[0];

  assert(wait_event(interpreter[0], POLLIN, monotonic_ms() + 100) ==
         WAIT_TIMEOUT);

  close(sockets[1]);
  int64_t started = monotonic_ms();
  assert(wait_event(interpreter[0], POLLIN, started + 5000) == WAIT_LOST);
  assert(monotonic_ms() - started < 1000);
  assert(!running && controller_lost);

  close(sockets[0]);
  close(interpreter[0]);
  close(interpreter[1]);
  forget_controller();
}

int main(void) {
  test_bridge_node_name();
  test_fragmented_prompt();
  test_linear_response_scan();
  test_closed_port_ends_a_wait();
  test_closed_port_abandons_a_command();
  test_closed_distribution_ends_a_wait();
  puts("C prompt framing, linear scan and lost-controller regressions passed");
  return 0;
}
