package navcore

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

// Which gh zdit runs, and how a gh that does not run is told apart from GitHub's errors.
// A fake gh (a shell script) answers; no test runs the real gh or reaches GitHub.

@(private = "file")
FAKE_GH :: `#!/bin/sh
case "$1" in
repo) printf '{"nameWithOwner":"acme/widget","url":"https://github.example/acme/widget"}\n' ;;
api) for a; do last=$a; done; grep -q viewer "$last" && printf '{"data":{"viewer":{"login":"me"}}}\n' ;;
*) echo "fake gh: unexpected $*" >&2; exit 1 ;;
esac
`

@(test)
find_program_skips_what_cannot_run :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)
	tmp, _ := os.temp_directory(context.allocator)
	dir, derr := os.make_directory_temp(tmp, "zdit-find-program-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
	}
	sub :: proc(dir, name: string) -> string {
		p := fmt.aprintf("%s/%s", dir, name)
		_ = os.make_directory(p)
		return p
	}
	plain, runs, brew, folder := sub(dir, "plain"), sub(dir, "runs"), sub(dir, "brew"), sub(dir, "folder")
	_ = os.write_entire_file(fmt.tprintf("%s/gh", plain), "")
	_ = os.chmod(fmt.tprintf("%s/gh", plain), {.Read_User, .Write_User})
	for d in ([]string{runs, brew}) {
		_ = os.write_entire_file(fmt.tprintf("%s/gh", d), FAKE_GH)
		_ = os.chmod(fmt.tprintf("%s/gh", d), {.Read_User, .Write_User, .Execute_User})
	}
	_ = os.make_directory(fmt.tprintf("%s/gh", folder))

	// The first executable file in PATH, past a file that cannot run.
	testing.expect_value(t, find_program_in("gh", "", false, fmt.tprintf("%s:%s", plain, runs), {brew}), fmt.tprintf("%s/gh", runs))
	// A Finder launch's PATH has no Homebrew folder: the fallback folders have it.
	testing.expect_value(t, find_program_in("gh", "", false, fmt.tprintf("/usr/bin:/bin:%s", folder), {brew}), fmt.tprintf("%s/gh", brew))
	testing.expect_value(t, find_program_in("gh", "", false, "", {plain, folder}), "")
	// An explicit path wins, also over PATH; one that is not there finds nothing.
	testing.expect_value(t, find_program_in("gh", fmt.tprintf("%s/gh", brew), true, runs, nil), fmt.tprintf("%s/gh", brew))
	testing.expect_value(t, find_program_in("gh", fmt.tprintf("%s/none", dir), true, runs, {brew}), "")
}

@(test)
gh_runs_the_found_program :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)
	tmp, _ := os.temp_directory(context.allocator)
	dir, derr := os.make_directory_temp(tmp, "zdit-gh-program-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
	}
	gh := fmt.aprintf("%s/gh", dir)
	_ = os.write_entire_file(gh, FAKE_GH)
	_ = os.chmod(gh, {.Read_User, .Write_User, .Execute_User})
	plain := fmt.aprintf("%s/plain-gh", dir)
	_ = os.write_entire_file(plain, FAKE_GH)
	_ = os.chmod(plain, {.Read_User, .Write_User})

	{
		// By its full path, with the GraphQL body in the --input file.
		g := Gh{dir = dir, program = gh}
		err := gh_repo_resolve(&g, context.allocator, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, g.repo, Gh_Repo{"github.example", "acme", "widget", "me"})
	}
	{
		g := Gh{dir = dir, program = fmt.aprintf("%s/missing-gh", dir)}
		err := gh_repo_resolve(&g, context.allocator, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.No_Gh)
		testing.expect(t, strings.contains(err.message, "brew install gh") && strings.contains(err.message, "ZDIT_GH"))
	}
	{
		// There, but it cannot run: not "not installed".
		g := Gh{dir = dir, program = plain}
		err := gh_repo_resolve(&g, context.allocator, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Start)
		testing.expectf(t, strings.contains(err.message, "did not start") && strings.contains(err.message, plain), "message %q", err.message)
	}
}
