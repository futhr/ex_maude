#!/bin/sh
# Fake Maude for backend lifecycle tests: speaks just enough of the prompt
# protocol to drive ExMaude.Backend.Port without a real interpreter.
#
#   * prints the `Maude> ` prompt immediately and after every command
#   * `hang ...` lines produce no response (simulates a wedged interpreter
#     stuck in an unbounded rewrite)
#   * `brood ...` lines start a child of their own and then produce no
#     response, like `hang`. With a journal, the child's process id is written
#     to the journal file's name followed by `.brood`
#   * `die ...` lines exit without a response (simulates a crashed
#     interpreter: readers observe EOF)
#   * `slow ...` lines answer after half a second
#   * `quit` exits cleanly
#   * `delay SECONDS ...` lines answer after that many seconds
#   * FAKE_MAUDE_JOURNAL names a directory where every command is recorded
#     before it is handled, in one file per interpreter whose name starts with
#     the process id
#   * anything else is echoed back as a String result so tests can correlate
#     each response with the exact command that produced it

journal=
if [ -n "$FAKE_MAUDE_JOURNAL" ]; then
  # Process ids are reused; the suffix keeps one file per interpreter.
  journal=$(mktemp "$FAKE_MAUDE_JOURNAL/$$.XXXXXX") || exit 1
fi

printf 'Maude> '

while IFS= read -r line; do
  if [ -n "$journal" ]; then
    printf '%s\n' "$line" >>"$journal"
  fi
  case "$line" in
    quit*)
      exit 0
      ;;
    hang*)
      # Stop this process itself instead of spawning `sleep`: backend timeout
      # cleanup can then kill the complete fake without leaving a grandchild
      # holding the test runner's output descriptors open.
      kill -STOP "$$"
      ;;
    brood*)
      # A descendant that only ending the whole process group removes.
      sleep 600 &
      if [ -n "$journal" ]; then
        printf '%s\n' "$!" >"$journal.brood"
      fi
      kill -STOP "$$"
      ;;
    slow*)
      sleep 0.5
      printf 'result String: "echo:%s"\nMaude> ' "$line"
      ;;
    delay*)
      # Unquoted on purpose: the second word is the duration.
      set -- $line
      sleep "$2"
      printf 'result String: "echo:%s"\nMaude> ' "$line"
      ;;
    die*)
      exit 1
      ;;
    Warning:*)
      printf '%s\nMaude> ' "$line"
      ;;
    invalid_utf8*)
      printf 'result String: "\377"\nMaude> '
      ;;
    oversized*)
      printf 'result String: "'
      count=0
      while [ "$count" -lt 256 ]; do
        printf 'x'
        count=$((count + 1))
      done
      printf '"\nMaude> '
      ;;
    *)
      printf 'result String: "echo:%s"\nMaude> ' "$line"
      ;;
  esac
done
