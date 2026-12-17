# jsonlkit

[![CI](https://github.com/zips/jsonlkit/actions/workflows/ci.yml/badge.svg)](https://github.com/zips/jsonlkit/actions/workflows/ci.yml)

One small, fast program for JSONL files: the one-record-per-line format used for fine-tuning sets, eval sets, RAG corpora and logs. Check every line, see what is in the file, remove repeats, split train and test sets without leaks, and sample.

```console
$ jsonlkit check chat.jsonl --require messages
chat.jsonl:4:47: the line ends before the JSON does (cut off, or a value split over two lines?)
chat.jsonl:5:1: empty line
chat.jsonl:6:1: a record should be a JSON object
chat.jsonl:7:1: missing the key "messages"
chat.jsonl: 7 records, 4 with problems

$ jsonlkit stats chat.jsonl
records      7
invalid      1  (see jsonlkit check)
empty lines  1
size         336 bytes, about 84 tokens
line length  48 bytes on average, longest 105 (line 2)

key                    in records   types
id                           4 100.0%  string
messages                     3  75.0%  array
```

That is [tests/data/chat.jsonl](tests/data/chat.jsonl), a small file with typical mistakes.

Written in Zig: one 300 KB file with nothing to install alongside it. On a 2-core machine it checks a million chat records (280 MB) in about a second, and removes their repeats in under three, about twice as fast as the same job in Python.

## Install

Download the file for your system from the [latest release](https://github.com/zips/jsonlkit/releases/latest) (Linux, macOS and Windows, Intel and ARM), unpack it, and put `jsonlkit` on your `PATH`. Or build it with [Zig](https://ziglang.org) 0.14:

```bash
git clone https://github.com/zips/jsonlkit && cd jsonlkit
zig build -Doptimize=ReleaseFast     # the program is zig-out/bin/jsonlkit
```

## Commands

```bash
jsonlkit check data.jsonl                          # every bad line, with line and column; exit 1 if any
jsonlkit check data.jsonl --require messages,id    # and every record must have these keys
jsonlkit stats data.jsonl                          # counts, size, tokens, keys and their types (--json)
jsonlkit dedupe data.jsonl -o unique.jsonl         # drop repeated records, keep the first
jsonlkit dedupe data.jsonl --key prompt -o u.jsonl # drop records whose prompt was already seen
jsonlkit split data.jsonl --test 0.1 --val 0.1     # data.train.jsonl, data.test.jsonl, data.val.jsonl
jsonlkit split chunks.jsonl --key doc_id           # every chunk of a document goes to the same side
jsonlkit sample data.jsonl -n 200 --seed 1         # 200 records at random, in file order
jsonlkit shuffle data.jsonl --seed 1 -o mixed.jsonl
cat data.jsonl | jsonlkit stats -                  # - reads standard input
```

**check** reports empty lines, lines that are cut off or not JSON, records that aren't objects (`--any` allows them), keys repeated inside one object, and missing keys, each with its line and column, the way compilers report errors. It lists the first 50 and counts the rest.

**dedupe** compares records as JSON, so `{"a": 1}` and `{"a":1}` are the same record; lines that are not JSON are compared as written and never dropped for being broken. With `--key`, two records are repeats when that key holds the same value.

**split** decides each record's side from a hash of its content (or of its `--key` value) and the seed. Adding records later never moves the ones already split, so a test set stays a test set as the data grows, and with `--key` related records can't leak from training into test. Shares are close to, not exactly, what you ask for.

**stats** estimates tokens at about four characters each: a guide for planning, not a tokenizer.

Byte order marks and Windows line endings are handled. The whole file is read into memory, so a file can be as large as your RAM.

## Develop

```bash
zig build test        # unit tests
bash tests/cli.sh     # end-to-end checks of the built program
```

CI runs both on Linux and Windows and builds every release target, macOS included, by cross-compiling from Linux (Zig 0.14 cannot link on GitHub's newest macOS image). Publishing a GitHub release attaches the binaries.

MIT licensed.
