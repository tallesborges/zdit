# zdit

Keyboard-first code navigator for macOS, with small Vim-style edits, in Odin (AppKit + Core Text + Metal). `zdit --help` (`app/main.odin`) is the user guide; `build.sh` says how to build, test, and install.

## Principles

- Keyboard-first, Vim-inspired. The mouse complements the keyboard; it never replaces it. Every action has a key in `navcore/keymap.odin`, so Cmd-/ and Cmd-P list it.
- zdit writes a project file only on the user's explicit Cmd-S after an edit in the code (`navcore/edit.odin`): no autosave, and unsaved edits are never dropped or overwritten without asking. It never writes Git state, with one exception: PR review worktrees (`navcore/pr_worktree.odin`), and only after the user confirms. They live at `<main>-worktrees/pr-<N>`, never touch the user's checkout or branches (fetch writes no ref or FETCH_HEAD, hooks are off), and are moved or removed only when zdit made them and nothing would be lost, never forced. Diffs, history, previews, the chat transcript, binary and non-UTF-8 files, and links stay read-only. The chat's agent changes files through ZDX, not through zdit.
- GitHub is written only by an explicit key in a PR review (`navcore/pr_review.odin`): a viewed mark, a draft saved to the viewer's pending review, or a submit after a question. Opening, reading, and leaving a review write nothing; one write runs at a time, against the reviewed head (anchors checked on the pinned diff; Approve refused on a newer head). zdit never discards a pending review, applies suggestions, merges, or pushes.
- The UI never waits. Git, `rg`, parsing, and the ZDX engine run on worker threads. A result applies only to what it was for (the file, the thread, the selection), never by a global counter, and a stale result is dropped.
- When zdit is not sure, it asks. For example, Cmd-W asks before closing a shell when zdit cannot tell what runs there.
- `navcore/` holds the logic and no AppKit; `app/` holds the window, drawing, and input.
- The chat is a client of the ZDX engine socket (`navcore/engine.odin`). zdit features use ordinary engine operations; for example, code chips travel in the message text (`navcore/selection_text.odin`).
- The chat transcript is a read-only Markdown document, like a `.md` file in the code. Text behavior that fits both (motions, selection, search, Markdown tables and links) is one shared procedure that both views call, for example `navcore/md_table.odin` and `literal_hits` in `navcore/search_labels.odin`. Each view keeps its own cursor and query, and its own host work (editing and saving in the code; streaming and tool lines in the chat). A test runs the same fixture through both (`navcore/md_table_hosts_test.odin`).

## Verify

- `./build.sh test` builds two test programs and runs them at once: navcore with syntax, and the app. App tests are headless: no window, but a real Git, shell, and libghostty. Set `ZDIT_PREVIEW_DIR` to save their frames as offscreen PNGs. Each program sets its environment in its `testenv_test.odin` (test shells without the user's zsh files; git without the xcrun shim).
- A test that starts shells holds `shell_test_lock`: shells are matched to panes by start time within one process. The app tests stay a separate program from navcore's because navcore's fixtures start `/bin/sh` children too.
- Test a flow through the real key handler (`handle_key`), not only the procedures under it.
- Tests wait for a condition with a deadline, never for a fixed time. A sleep that hides a race fails later on a slower run.
- Chat tests use a fake engine on a Unix socket. To test against a real engine, run one with its own `ZDX_HOME`, never the user's.
- When a test run hangs, `sample <pid>` the test process before you stop it: the stacks show the cause.
- `tools/measure.py` measures launch and key-to-frame times on real screen output (it opens a window).

## Pitfalls

- `odin build` compiles `_test.odin` files into the app too, so their `@(init)` procedures run in the release. A test setup must check `when ODIN_TEST`. One that did not (2026-11) gave the app's terminal an empty `ZDOTDIR` (zsh without the user's config: no colors, no completion) and a changed `PATH`. Every `build.sh` build runs `release_check`: the new binary's `--help` with an empty `TMPDIR` and `HOME` must write nothing.
- Start programs only with `navcore.process_start`/`process_exec` (posix_spawn), never `os.process_start`/`os.process_exec`. Those fork, and a fork while libghostty's `ghostty_init` runs `setlocale` freezes the whole process: fork locks malloc, then waits for the locale lock that `setlocale` holds while it waits for malloc (found 2026-11, see `navcore/spawn.odin`). `navcore.test_no_fork_spawns` fails on a new fork-based call.
- App tests run off the main thread, so they must not call NSEvent text lookups: `charactersByApplyingModifiers` waits for the main queue and hangs.
- Tree-sitter grammars are pinned in `syntax/languages.manifest`, which says how to add one; the first build fetches them (`tools/deps.sh`). Ctrl-Shift-F needs `rg`.
- The Cmd-J terminal statically links libghostty from a pinned Ghostty commit (`tools/ghostty.sh`). It needs `mise` (for Zig 0.15.2) and Xcode, and the first build takes about 15 minutes. `ZDIT_GHOSTTY_GIT=<local Ghostty repo>` fetches the commit offline. It does not depend on zmux.
