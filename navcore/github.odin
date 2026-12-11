package navcore

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// GitHub through the GitHub CLI (`gh`) and its own login: zdit reads no token and keeps
// none. Every request is one `gh` run, started with posix_spawn in the project's folder,
// so gh picks the repository (its default repo, else its remotes) and the host as it
// does in a terminal. GraphQL requests go as `gh api graphql --hostname <host> --input
// <file>`: the body (query and variables, with comment text) is in a 0600 file in a 0700
// folder, removed after the run, never in the arguments.
//
// The procedures here wait for gh: call them on a worker thread (github_pr.odin has the
// job for that). A test gives Gh.exec a fake that answers without gh (github_test.odin).

GH_PAGE :: 100 // nodes per page, GitHub's most
GH_PAGES_MAX :: 50 // pages of one list; a longer list is cut, and said so

Gh_Reply :: struct {
	started:     bool, // false: gh did not run
	start_error: string, // when it did not run: why, "" when gh was not found
	exit_code:   int,
	stdout:      string,
	stderr:      string,
}

// `args` come after the program name; `input`, when not empty, is the request body.
Gh_Exec :: #type proc(g: ^Gh, args: []string, input: string, allocator: runtime.Allocator) -> Gh_Reply

Gh_Repo :: struct {
	host:   string, // github.com, or a GitHub Enterprise host
	owner:  string,
	name:   string,
	viewer: string, // the login gh uses on that host
}

Gh :: struct {
	dir:     string, // the project's folder: gh finds the repository from it
	repo:    Gh_Repo, // empty: gh_repo_resolve fills it
	exec:    Gh_Exec, // nil: the real gh
	data:    rawptr, // for exec
	program: string, // the real gh's path; "": find_gh
	pid:     ^i32, // optional: the running gh's pid (atomic), so another thread can stop it
	stop:    ^bool, // optional (atomic): when set, the next request is not sent
}

Gh_Error_Kind :: enum u8 {
	None,
	No_Gh, // gh is not installed
	Start, // gh is there but did not start
	Auth, // not logged in, or the login is no longer valid
	Scopes, // the login lacks a scope the request needs
	Sso, // the organization needs SAML SSO authorization for the token
	No_Repo, // no GitHub repository for this folder
	Not_Found,
	Forbidden,
	Rate_Limit,
	Network,
	Api, // another error from GitHub, with its message
	Bad_Reply, // a reply zdit cannot read
	Stopped,
	Stale, // the PR or the pending review changed since it was read: read it again
	Refused, // zdit did not send it (the message says why)
}

// `message` says what to do, for example the gh command that fixes the login.
Gh_Error :: struct {
	kind:    Gh_Error_Kind,
	message: string,
}

gh_error :: proc(kind: Gh_Error_Kind, message: string, allocator: runtime.Allocator) -> Gh_Error {
	return {kind, strings.clone(message, allocator)}
}

gh_stopped :: proc(g: ^Gh) -> bool {
	return g.stop != nil && sync.atomic_load(g.stop)
}

gh_run :: proc(g: ^Gh, args: []string, input: string, allocator: runtime.Allocator) -> Gh_Reply {
	if g.exec != nil {
		return g.exec(g, args, input, allocator)
	}
	return gh_exec_real(g, args, input, allocator)
}

// $ZDIT_GH, else gh in PATH, else the Homebrew folders (find_program).
find_gh :: proc(allocator := context.allocator) -> string {
	return find_program("gh", "ZDIT_GH", allocator)
}

@(private = "file")
gh_exec_real :: proc(g: ^Gh, args: []string, input: string, allocator: runtime.Allocator) -> Gh_Reply {
	program := g.program if len(g.program) > 0 else find_gh(context.temp_allocator)
	if len(program) == 0 {
		return {}
	}
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, program)
	append(&argv, ..args)
	if len(input) > 0 {
		tmp, _ := os.temp_directory(context.temp_allocator)
		dir, derr := os.make_directory_temp(tmp, "zdit-gh-*", context.temp_allocator)
		if derr != nil {
			return {started = true, exit_code = -1, stderr = "zdit: cannot make a private folder for the request"}
		}
		defer {
			_ = os.remove_all(dir)
		}
		_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
		file := fmt.tprintf("%s/body.json", dir)
		f, ferr := os.open(file, os.O_WRONLY | os.O_CREATE | os.O_EXCL, {.Read_User, .Write_User})
		if ferr != nil {
			return {started = true, exit_code = -1, stderr = "zdit: cannot write the request file"}
		}
		_, werr := os.write(f, transmute([]u8)input)
		os.close(f)
		if werr != nil {
			return {started = true, exit_code = -1, stderr = "zdit: cannot write the request file"}
		}
		append(&argv, "--input", file)
		return gh_spawn(g, argv[:], allocator)
	}
	return gh_spawn(g, argv[:], allocator)
}

@(private = "file")
gh_spawn :: proc(g: ^Gh, argv: []string, allocator: runtime.Allocator) -> Gh_Reply {
	state, out, errb, err := process_exec({command = argv, working_dir = g.dir}, allocator, g.pid)
	if g.pid != nil {
		sync.atomic_store(g.pid, 0) // reaped: a stop must not signal a reused pid
	}
	if err != nil {
		delete(out, allocator)
		delete(errb, allocator)
		if err == .Not_Exist {
			return {}
		}
		return {start_error = fmt.aprintf("%s: %s", argv[0], os.error_string(err), allocator = allocator)}
	}
	return {started = true, exit_code = state.exit_code if state.exited else -1, stdout = string(out), stderr = string(errb)}
}

// ---------------------------------------------------------------- errors

// The error for a failed gh run: `text` is gh's stderr (or GitHub's message), `type` a
// GraphQL error type when there is one.
gh_classify :: proc(g: ^Gh, text: string, type: string, allocator: runtime.Allocator) -> Gh_Error {
	host := g.repo.host if len(g.repo.host) > 0 else "github.com"
	low := strings.to_lower(text, context.temp_allocator)
	has :: proc(s: string, subs: ..string) -> bool {
		for sub in subs {
			if strings.contains(s, sub) {
				return true
			}
		}
		return false
	}
	brief := strings.trim_space(text)
	brief = strings.trim_prefix(brief, "gh: ")
	if i := strings.index_byte(brief, '\n'); i >= 0 {
		brief = brief[:i]
	}
	if len(brief) > 300 {
		brief = brief[:300]
	}
	switch {
	case type == "INSUFFICIENT_SCOPES" || has(low, "insufficient_scopes", "required scopes", "missing required scope"):
		return {.Scopes, fmt.aprintf("The GitHub CLI login lacks a scope zdit needs. Run: gh auth refresh --hostname %s --scopes repo", host, allocator = allocator)}
	case has(low, "saml"):
		return {.Sso, fmt.aprintf("The organization needs SSO for the GitHub CLI token. Run: gh auth refresh --hostname %s, then authorize it for SSO", host, allocator = allocator)}
	case has(low, "gh auth login", "not logged in", "no oauth token", "authentication required"):
		return {.Auth, fmt.aprintf("The GitHub CLI is not logged in to %s. Run: gh auth login --hostname %s", host, host, allocator = allocator)}
	case has(low, "http 401", "bad credentials"):
		return {.Auth, fmt.aprintf("The GitHub CLI login for %s is no longer valid. Run: gh auth login --hostname %s", host, host, allocator = allocator)}
	case type == "RATE_LIMITED" || has(low, "rate limit"):
		return {.Rate_Limit, fmt.aprintf("GitHub's rate limit is reached; try again later (%s)", brief, allocator = allocator)}
	case has(low, "no git remotes", "none of the git remotes", "not a git repository", "unable to determine base repository"):
		return {.No_Repo, strings.clone("This folder has no GitHub repository: add a GitHub remote, or run: gh repo set-default", allocator)}
	case type == "NOT_FOUND" || has(low, "could not resolve to", "http 404"):
		return {.Not_Found, fmt.aprintf("Not found on GitHub: %s", brief, allocator = allocator)}
	case type == "FORBIDDEN" || has(low, "http 403", "forbidden"):
		return {.Forbidden, fmt.aprintf("GitHub refused it: %s", brief, allocator = allocator)}
	case has(low, "error connecting", "dial tcp", "no such host", "i/o timeout", "connection refused", "tls handshake"):
		return {.Network, fmt.aprintf("Cannot reach %s: %s", host, brief, allocator = allocator)}
	}
	return {.Api, fmt.aprintf("GitHub: %s", brief if len(brief) > 0 else "the request failed", allocator = allocator)}
}

gh_reply_error :: proc(g: ^Gh, r: Gh_Reply, allocator: runtime.Allocator) -> Gh_Error {
	if !r.started && len(r.start_error) > 0 {
		return {.Start, fmt.aprintf("The GitHub CLI (gh) did not start: %s", r.start_error, allocator = allocator)}
	}
	if !r.started {
		return gh_error(.No_Gh, "The GitHub CLI (gh) is not installed: zdit looked in PATH, /opt/homebrew/bin, and /usr/local/bin. Install it (brew install gh) or set ZDIT_GH to its path, then run: gh auth login", allocator)
	}
	if gh_stopped(g) {
		return gh_error(.Stopped, "stopped", allocator)
	}
	return gh_classify(g, r.stderr if len(strings.trim_space(r.stderr)) > 0 else r.stdout, "", allocator)
}

// ---------------------------------------------------------------- GraphQL

Gh_Value :: union {
	string,
	int,
	bool,
}

// A variable not given is null in the request.
Gh_Var :: struct {
	name:  string,
	value: Gh_Value,
}

gh_body :: proc(query: string, vars: []Gh_Var, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"query":`)
	json_quote(&b, query)
	strings.write_string(&b, `,"variables":{`)
	for v, i in vars {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		json_quote(&b, v.name)
		strings.write_byte(&b, ':')
		switch x in v.value {
		case string:
			json_quote(&b, x)
		case int:
			fmt.sbprint(&b, x)
		case bool:
			strings.write_string(&b, "true" if x else "false")
		case:
			strings.write_string(&b, "null")
		}
	}
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

// One GraphQL request. `data` (the reply's "data") is in `scratch`; an error message is
// in `allocator`. A reply with "errors" is an error, also when it has data.
gh_graphql :: proc(g: ^Gh, query: string, vars: []Gh_Var, scratch, allocator: runtime.Allocator) -> (data: json.Value, err: Gh_Error) {
	if gh_stopped(g) {
		return nil, gh_error(.Stopped, "stopped", allocator)
	}
	host := g.repo.host if len(g.repo.host) > 0 else "github.com"
	r := gh_run(g, {"api", "graphql", "--hostname", host}, gh_body(query, vars, scratch), scratch)
	if !r.started || gh_stopped(g) {
		return nil, gh_reply_error(g, r, allocator)
	}
	v, ok := json_line(r.stdout, scratch)
	if ok {
		if errs := jarr(v, "errors"); len(errs) > 0 {
			e := errs[0]
			return nil, gh_classify(g, jstr(e, "message"), jstr(e, "type"), allocator)
		}
		if r.exit_code == 0 {
			if d := jget(v, "data"); !jnull(d) {
				return d, {}
			}
		}
	}
	if r.exit_code != 0 {
		return nil, gh_reply_error(g, r, allocator)
	}
	return nil, gh_error(.Bad_Reply, "GitHub sent a reply zdit cannot read", allocator)
}

// The value at `path` (object keys) under `v`.
jpath :: proc(v: json.Value, path: ..string) -> json.Value {
	v := v
	for k in path {
		v = jget(v, k)
	}
	return v
}

// All nodes of one connection, page after page from `after` ("" the first). The query
// takes `$after: String` and the connection, with pageInfo{hasNextPage endCursor} and
// nodes, is at `path` under data. `cut`: there were more than GH_PAGES_MAX pages.
gh_nodes :: proc(g: ^Gh, query: string, vars: []Gh_Var, path: []string, after: string, nodes: ^[dynamic]json.Value, scratch, allocator: runtime.Allocator) -> (cut: bool, err: Gh_Error) {
	vs := make([dynamic]Gh_Var, scratch)
	append(&vs, ..vars)
	append(&vs, Gh_Var{"after", nil})
	cursor := after
	for _ in 0 ..< GH_PAGES_MAX {
		vs[len(vs) - 1].value = cursor if len(cursor) > 0 else nil
		data, e := gh_graphql(g, query, vs[:], scratch, allocator)
		if e.kind != .None {
			return false, e
		}
		conn := jpath(data, ..path)
		if _, is_obj := conn.(json.Object); !is_obj {
			return false, gh_error(.Not_Found, "Not found on GitHub (it may have been deleted)", allocator)
		}
		append(nodes, ..jarr(conn, "nodes")[:])
		info := jget(conn, "pageInfo")
		if !jbool(info, "hasNextPage") {
			return false, {}
		}
		next := jstr(info, "endCursor")
		if len(next) == 0 || next == cursor {
			return false, gh_error(.Bad_Reply, "GitHub sent a page without a next cursor", allocator)
		}
		cursor = next
	}
	return true, {}
}

// ---------------------------------------------------------------- the repository

// Fills g.repo (in `allocator`) from `gh repo view` in g.dir and the viewer's login.
// Does nothing when it is already known.
gh_repo_resolve :: proc(g: ^Gh, scratch, allocator: runtime.Allocator) -> Gh_Error {
	if len(g.repo.owner) > 0 && len(g.repo.name) > 0 && len(g.repo.host) > 0 && len(g.repo.viewer) > 0 {
		return {}
	}
	if gh_stopped(g) {
		return gh_error(.Stopped, "stopped", allocator)
	}
	if len(g.repo.owner) == 0 || len(g.repo.name) == 0 || len(g.repo.host) == 0 {
		r := gh_run(g, {"repo", "view", "--json", "nameWithOwner,url"}, "", scratch)
		if !r.started || r.exit_code != 0 {
			return gh_reply_error(g, r, allocator)
		}
		v, ok := json_line(r.stdout, scratch)
		owner, _, name := strings.partition(jstr(v, "nameWithOwner"), "/")
		host := ""
		if url := jstr(v, "url"); strings.has_prefix(url, "https://") || strings.has_prefix(url, "http://") {
			rest := url[strings.index(url, "://") + 3:]
			host, _, _ = strings.partition(rest, "/")
		}
		if !ok || len(owner) == 0 || len(name) == 0 || len(host) == 0 {
			return gh_error(.Bad_Reply, "gh repo view sent a reply zdit cannot read", allocator)
		}
		g.repo.owner = strings.clone(owner, allocator)
		g.repo.name = strings.clone(name, allocator)
		g.repo.host = strings.clone(host, allocator)
	}
	data, e := gh_graphql(g, "query{viewer{login}}", nil, scratch, allocator)
	if e.kind != .None {
		return e
	}
	login := jstr(jget(data, "viewer"), "login")
	if len(login) == 0 {
		return gh_error(.Bad_Reply, "GitHub did not say who is logged in", allocator)
	}
	g.repo.viewer = strings.clone(login, allocator)
	return {}
}

// Whether `v` is missing or JSON null.
jnull :: proc(v: json.Value) -> bool {
	_, is_null := v.(json.Null)
	return v == nil || is_null
}

// The remote (from `git remote -v` output) that fetches `repo`, or "" when none does.
// A PR's head, also a fork's, is fetched from the base repository as
// refs/pull/<n>/head: this names the remote to fetch it from.
gh_remote_for :: proc(remotes: string, repo: Gh_Repo) -> string {
	want := fmt.tprintf("%s/%s/%s", repo.host, repo.owner, repo.name)
	text := remotes
	for line in strings.split_lines_iterator(&text) {
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) != 3 || fields[2] != "(fetch)" {
			continue
		}
		if strings.equal_fold(remote_repo(fields[1]), want) {
			return fields[0]
		}
	}
	return ""
}

// "host/owner/name" of a remote URL: https://host/o/n(.git), git@host:o/n(.git),
// ssh://git@host(:port)/o/n(.git).
@(private = "file")
remote_repo :: proc(url: string) -> string {
	u := url
	if i := strings.index(u, "://"); i >= 0 {
		u = u[i + 3:]
	} else if c := strings.index_byte(u, ':'); c >= 0 {
		u = fmt.tprintf("%s/%s", u[:c], u[c + 1:]) // scp form
	}
	if at := strings.index_byte(u, '@'); at >= 0 && at < strings.index_byte(u, '/') {
		u = u[at + 1:]
	}
	host, _, path := strings.partition(u, "/")
	if c := strings.index_byte(host, ':'); c >= 0 {
		host = host[:c] // a port
	}
	path = strings.trim_suffix(strings.trim_suffix(path, "/"), ".git")
	return fmt.tprintf("%s/%s", host, path)
}
