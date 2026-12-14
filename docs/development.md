# Developing zdit

## Requirements

- macOS. The minimum version is unverified. The build tested on macOS 26.5.2 targets macOS 26.0.
- `odin`, `clang`, and `git`.
- Full Xcode and `mise` (for Zig 0.15.2). Every build includes the terminal panel, which needs `xcodebuild` to build libghostty.
- For text search across the project: `rg` (ripgrep).
- For GitHub pull requests: `gh` with a GitHub login.

The first build gets the pinned Tree-sitter grammars and builds the pinned libghostty. This can take about 15 minutes.

## Build and install

```sh
./build.sh            # optimized build at build/zdit
./build.sh test       # run the tests
./build.sh install    # copy to ~/.local/bin/zdit and make /Applications/zdit.app
```

To try zdit without installing it, run `./build/zdit .` after the first command.

Installation also copies the terminal resources to `~/.local/share/zdit`. Add `~/.local/bin` to your `PATH` to run `zdit` from any folder.

The installer signs the app automatically if it finds one valid Apple Development or Developer ID Application identity. If you have several, set the `ZDIT_CODESIGN_IDENTITY` environment variable to the thumbprint you want. Without an identity, you can explicitly use ad hoc signing:

```sh
ZDIT_CODESIGN_IDENTITY=- ./build.sh install
```

Ad hoc signing resets the app's macOS privacy grants on each update. See [build.sh](../build.sh) for all commands and signing options.