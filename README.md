<p>
  <img src="images/opnote.png" alt="opnote" width="110" align="middle">
  &nbsp;&nbsp;<code>opnote</code> is a small, standalone operator notes log utility program.
</p>

It appends timestamped JSONL entries to an `ops.log` file in the current
directory and pretty-prints them back — a lightweight running log of what you
did and when.

## Usage

```
opnote init                           # create ./ops.log (errors if it exists)
opnote started the nightly backup     # append a note
opnote -t bug login page returns 500  # append a tagged note
opnote --view                         # show recent entries (default 20)
opnote --view -n 50                   # show the last 50
opnote --view -t bug                  # filter by tag
```

A note is confirmed as it is written, and `--view` renders the log back:

```
$ opnote -t deploy shipped v2 to staging
  [2026-06-28 09:20:26 UTC] [deploy] shipped v2 to staging

$ opnote --view -n 3
  === ops.log (last 3 of 12) ===

  2026-06-28 09:18:02 UTC  started the nightly backup
  2026-06-28 09:19:40 UTC  [bug] login page returns 500
  2026-06-28 09:20:26 UTC  [deploy] shipped v2 to staging
```

Running `opnote <message>` before `opnote init` is an error — notes never
silently create a log, which keeps entries from landing in the wrong directory.

## Options

```
-t, --tag TEXT       Category tag (e.g. deploy, bug, todo)
-v, --view           View recent notes
-n, --count INTEGER  Number of entries to show (with --view)
-f, --file PATH      ops.log file to use (default: ./ops.log)
-C, --directory DIR  Operate in DIR instead of the current directory
--help               Show this message and exit.
```

A relative `-f` path is resolved under `-C`. An absolute `-f` path cannot be
combined with `-C` (that is an error). opnote never creates directories: the
target directory must already exist, and `-C missing/dir` errors specifically
that the directory is not there. When a log is missing, the error echoes your
`-C`/`-f` flags back in the suggested `init` command, so it is copy-pasteable.

## File format

One JSON object per line. Notes written by opnote look like:

```json
{"timestamp": "2026-06-28T09:20:26Z", "type": "note", "note": "text here", "operator": "alice", "tag": "deploy"}
```

The timestamp is UTC; `operator` comes from the environment (`$USER`). `--view`
also recognizes `tool_start` / `tool_end` entry types, so a log that mixes
program-generated run markers with hand-written notes displays correctly.

## Build

```
zig build              # produces zig-out/bin/opnote  (Zig 0.16.0)
zig build test         # run unit tests
```

Drop the binary somewhere on your `PATH` (e.g. `~/.local/bin`) and you are done.
