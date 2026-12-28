# Changelog

## Unreleased

- Start an adapter whose command has no arguments without a shell. A path with a space failed, and shell syntax ran.

## 0.1.3 - 2026-12-28

- Accept the response to `Session#set_exception_breakpoints` without breakpoints, which the protocol allows. The request failed with an error although the adapter had set them.
- Send `cancel` only to adapters that support it.
- Allow `Session#evaluate` while the debuggee runs.
- Add `Session#step_in_targets`, whose ids `#step_in` takes.

## 0.1.2 - 2026-12-24

- Accept messages numbered 0, as `lldb-dap` sends them, and `null` bodies and arguments.
- Fail only the affected request when an adapter sends an invalid response, and skip invalid events, instead of ending the session.
- Do not send `configurationDone` to adapters that do not support it.
- Allow `Session#disconnect` after the debuggee has terminated.
- Make `Session#capabilities` available to `initialized` event handlers.
- Add `Session#exception_info`, `#data_breakpoint_info`, `#step_back`, and `#reverse_continue`.

## 0.1.1 - 2026-09-16

- Fixed debug adapter process shutdown on Windows

## 0.1.0 - 2026-09-16

- Initial release
