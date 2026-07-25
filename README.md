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
opnote merge a/ops.log b/ops.log      # combine logs, sorted, to stdout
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

## Merging logs

`opnote merge` combines any number of log files into one, with all entries
sorted by timestamp. It composes with `find`, so collecting every log under a
tree is one line:

```
find . -name ops.log | xargs opnote merge            # merged log on stdout
find . -name ops.log | xargs opnote merge -o ops.log # ... or into a file
```

Merging is built to never lose data:

- Original lines are preserved byte-for-byte — entries are sorted, never
  rewritten. The sort is stable, so entries with equal timestamps keep their
  input order.
- A line that is not a valid entry (say someone pressed return mid-line while
  editing) stays attached directly below the entry it followed in its source
  file, so it is easy to find and fix up later. Lines before the first entry
  in a file sort to the front of the output.
- If the `-o` file already exists, it is first copied to a timestamped
  `.bak-` file, then replaced atomically. Since inputs are read fully before
  writing, the output may safely be one of the inputs.
- Entries that appear identically in multiple inputs are collapsed to one
  copy (byte-identical blocks only); a summary of what was merged, removed,
  or kept is reported on stderr.

## Options

```
-t, --tag TEXT       Category tag (e.g. deploy, bug, todo)
-v, --view           View recent notes
-n, --count INTEGER  Number of entries to show (with --view)
-f, --file PATH      ops.log file to use (default: ./ops.log)
-C, --directory DIR  Operate in DIR instead of the current directory
-o, --output PATH    Write merged log to PATH (with merge; default: stdout)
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
