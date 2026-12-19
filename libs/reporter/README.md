# heals-reporter

Copyright 2026 milsiz LLC. Licensed under the Apache License, Version 2.0 (see LICENSE).

Reporting for a heals install: what the healer sees and decides goes to
sinks, each on or off, each at its own detail level. Reporting is additive;
it never changes what heals decides.

Status: early. Built so far:

- `Reporter.Record`: one thing an install saw or decided.
- `Reporter.Strip`: the fixed strip step. Removes addresses, host names and
  secret-like values from every text field, before any sink sees it.
- `Reporter.Detail`: the detail levels. `none` sends nothing, `stack` sends
  versions, signal, remedy and verdict, and `full` adds the recipe and the
  post-mortem.
- `Reporter.Sink.JSONL`: an internal sink, one JSON object per line in a file.
- `Reporter.Config` and `Reporter.open/1`, `Reporter.emit/2`: settings, and
  sending a record to every enabled sink.

Not built yet: the RSS or Atom feed, the chat webhook sink, entry files in the
OSV-style format, metrics, the registry, and the Docker image.

## Use

    mise install
    mise exec -- mix test

Each sink is listed in settings with `module`, `enabled` (off by default),
`detail` and `opts`. A sink that is not enabled gets nothing.
