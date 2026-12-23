# Simulator QA app files

This page covers how `sim snap` and `qa run` keep the files an app writes about itself, such as a
log, an action trace or a list of failed requests. Read it to turn the copy on, or when a step or a
flow row has no app files. Flow evidence in general is in
[`simulator-qa-flows.md`](simulator-qa-flows.md#what-a-flow-leaves).

## Turning it on

Name the folder in `.swiftgate.toml`, relative to the app's data container:

```toml
[qa]
app_files = "Library/Application Support/Diagnostics"
```

A blank path, an absolute one, or one with a `.` or `..` part is a config error. A brownfield
clone has no such key.

## Where the copies go

| Command | Copy | When |
|---|---|---|
| `sim snap` | `sim/steps/<NNN>.app-files/`, which the step's `appFiles` key names | after the step's captures, also when the app has exited |
| `qa run` | `qa/<NN>-<requirement>.flow/app-files/`, listed in the row's evidence | after the batch, whether it passed or failed, and before any state row |

Each copy is the whole folder as it was at that moment. `swiftgate` copies the files unchanged and
redacts nothing, so run QA only on fake data.

## When a copy is missing

App files never pass or fail a step or a row. A missing copy says why:

- `sim snap --json` prints the reason as `appFilesGap`, with `appFiles` `null`. The run's
  `sim/agent-device.log` keeps it too, and a `sim.app-exited` message ends with it.
- `qa run` reports a `qa.evidence-unsaved` nit for the row, on every run and not only `--final`.

The usual reason is that the app made no such folder. The others are a failed
`simctl get_app_container` and a config that doesn't load.
