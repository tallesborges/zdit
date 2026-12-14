# zdit

![zdit: Fast, keyboard-first editing for macOS](docs/assets/hero.png)

zdit is a native macOS editor for reading code, making small edits, and reviewing changes with Vim-style keys. Open a single file without scanning the project first.

![A Go function and its callers in the references list](docs/assets/demo.png)

## Quickstart

You need macOS, full Xcode, Git, Odin, and mise. Install ripgrep (`rg`) for project search. The first build downloads dependencies and can take about 15 minutes.

```sh
git clone https://github.com/tallesborges/zdit.git
cd zdit
./build.sh
./build/zdit .
```

Press `Space f`, type `app/main.odin`, then press `Enter`. Use `gs` to list declarations.

## Everyday work

- Search for files, text, or declarations across a project.
- Find declarations (`gd`) and uses (`gr`) in the current file.
- Inspect Git changes and commit history beside your code.
- Review GitHub pull requests in separate worktrees with `gh`.
- Open the terminal with `Cmd-J`.
- Attach code to ZDX chat with `Cmd-L`.

Press `i` to edit and `Esc` to stop. Only `Cmd-S` saves your edits. `Cmd-/` lists shortcuts.

## Benchmarks

Opening the VS Code 1.148.0 source tree (21,627 tracked files) on the same M2 Max MacBook Pro. Medians of five warm runs after one warm-up:

| Metric | zdit `18effcf` | Zed 1.30.2 |
|---|---:|---:|
| First visible window | 0.18 s | 0.29 s |
| Time until CPU settled | 0.20 s | 0.97 s |
| Peak memory footprint | 123 MiB | 183 MiB |

The editors do different work at launch. A quiet CPU does not mean every feature is ready. zdit indexes project symbols on demand, not at startup.

## Docs

- [Usage](docs/usage.md): Open projects and files, learn the keys, and connect ZDX.
- [Development](docs/development.md): Build, test, install, and sign the Mac app.
- [Benchmarks](docs/benchmarks.md): Method, samples, and full results.