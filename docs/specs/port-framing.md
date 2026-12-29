# One Maude reply at a time

A Port worker sends one command and waits for one prompt before writing
the next command. Use the same byte decoder for startup, file preloads and
command replies. The C bridge and the Rust reader own their own decoders.

The delimiter is the seven bytes `Maude> ` at the start of output or
immediately after a CR or LF. The line ending belongs to the reply. A
space after the greater-than sign is mandatory. A prompt inside a result
line is ordinary data. A program that prints the whole delimiter at the
start of a line is indistinguishable from the interactive interpreter.
Run trusted Maude code that follows this protocol, one command per call.

Changing the read boundaries must leave the first reply and all remaining
bytes unchanged. Preserve any bytes after the delimiter for the caller
of the decoder. On a worker with one command in flight, extra bytes in
that read have no owner. Refuse the reply and retire that session.
The worker cannot look ahead into future reads. The Port protocol does
not support multiple commands in one request or asynchronous output.

Count bytes before trimming or decoding text. At exactly the configured
limit, allow the prompt, including a split prompt. While waiting,
discount only a possible prefix at a line boundary. Once the payload
exceeds the limit, return `:response_too_large` without waiting for a
timeout. Never pass a prefix to the result parser. Keep the existing
absolute deadlines and caller ownership checks. Scan each new chunk
once with bounded overlap. Retain the chunks until a complete prompt
arrives, then join them once.

## Evidence

Compare with a flat byte recognizer at every cut of short transcripts,
including partial prompts, CRLF, escaped text, multibyte data and two
successive replies. Generate larger arbitrary partitions and vary the
limit. Check startup and timeout behavior in the worker. Compare quoted
values through a live Maude process and check the following command.

Use Maude reachability to compare the compiled single-byte transitions
with a separate line grammar. Cover every byte from every active state.
A changed boundary or premature completion must produce a disagreement.
This finite comparison covers the byte transitions. Whole-chunk skipping,
byte accounting and OS scheduling need separate execution tests.

## Run the checks

```sh
mix test test/ex_maude/backend/port_reply_test.exs test/ex_maude/backend/port_lifecycle_test.exs
mix test --include integration test/ex_maude/backend/port_prompt_model_test.exs test/ex_maude/backend/port_test.exs
mix test.nif
mix test.cnode
mix bench
```

The [harness](https://github.com/futhr/ex_maude/blob/main/test/ex_maude/backend/port_prompt_model_test.exs)
records 256 observations for each of eight active cursors. It groups
bytes only after checking agreement within each of nine classes. The
[model](https://github.com/futhr/ex_maude/blob/main/test/support/port_framing.maude) pairs the grammar cursor
with the observed cursor. Maude [searches reachable pairs](https://maude.cs.illinois.edu/manual/maude-manualch5.html)
until a mismatch or exhaustion. Require nine reachable pairs, including
completion, and no mismatch. Then require witnesses for three altered
tables. The NIF and C-Node tests share the live string corpus. The
Port model makes no claim about those readers.
