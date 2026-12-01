# zdit

zdit is a code navigator for macOS. You use it mostly with the keyboard, with keys like Vim's. It can also do small edits.

It is written in Odin and uses AppKit, Core Text, and Metal.

## What it does

- Shows a folder as a file tree and the open file with syntax colors (Tree-sitter).
- Finds files by name, text in all files, and declarations in a file or in the project.
- Goes to a declaration and lists the uses of a name (`gd`, `gr`).
- Shows Git changes in a sidebar, the commit history, and change marks next to the code.
- Has a terminal panel (libghostty) and a chat pane for the ZDX agent.
- Keeps several projects in one window.
- Edits the open file in Insert mode. zdit writes the file only when you push Cmd-S.

## Requirements

- macOS 13 or later.
- `odin`, `clang` (Xcode command line tools), and `git`.
- For the terminal panel: `mise` (for Zig 0.15.2) and Xcode.
- For text search in all files: `rg` (ripgrep).

The first build gets the pinned Tree-sitter grammars and builds the pinned libghostty. This can take about 15 minutes.

## Build and install

```sh
./build.sh            # optimized build at build/zdit
./build.sh test       # run the tests
./build.sh install    # copy to ~/.local/bin/zdit and make /Applications/zdit.app
```

`build.sh` gives all the commands and the options for app signing.

## Open a folder

```sh
zdit                              # the current folder
zdit ~/code/my-project            # a folder
zdit ~/Downloads/notes.md         # a file alone (its project when a command needs it)
zdit ~/code/my-project src/app.c  # a folder and a file in it
zdit . src/app.c --line 42        # a file at line 42
```

When you do not give a file, zdit shows the `README.md` of the folder (else `readme.md`). When the folder does not have one, zdit shows the file tree.

The macOS app opens the last project that you used. If that folder is gone, it opens your home folder.

A file that you open with zdit from Finder (or with `zdit <file>`) opens in a new window, with only that file and no tree. zdit reads its project (the Git project of the file, else its folder) only when you use a command that needs it, such as Cmd-B or Space f; the file, its cursor, and its unsaved edits stay. Each file gets its own window, also when it is already open in another one. The app can open text and source files, but it is not their default app until you choose it in Finder (Get Info, Open with, Change All).

## First keys

| Key | Action |
| --- | --- |
| Space f | Find a file by name |
| Ctrl-Shift-F | Find text in all files |
| gs | Declarations in this file |
| gd / gr | Go to the declaration / list the uses |
| vaf / vac / vaa | Select the function / class / argument around the cursor (`i`: only the inside) |
| viw / vi" / vi( | Select the word / the string / inside the brackets (also `'` `` ` `` `[` `{`) |
| S | Select a syntax node by its label |
| Option-Up / Option-Down | Select a larger syntax node / go back a step |
| Ctrl-O | Go back |
| Cmd-B | Show or hide the file tree |
| Cmd-0 | Git changes |
| Cmd-J | Terminal |
| Cmd-L | ZDX chat (start the engine first: `zdx service start engine`) |
| Cmd-Option-N | Projects |
| Cmd-P | All commands |
| Cmd-/ | All keys |
| i, then Esc | Start and stop Insert mode |
| Cmd-S | Save the file |

For all keys and options, run `zdit --help`.
