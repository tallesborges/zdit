package navcore

import "base:runtime"
import "core:fmt"

// The PRs tab's source on GitHub: the service in github_pr.odin (gh with the user's
// login), its results turned into the tab's Prs_ types. Reads only.

// `fake` (tests): a gh replacement and its data, read-only while jobs run; nil: gh.
prs_github_source :: proc(fake: ^Prs_Github_Fake = nil) -> Prs_Source {
	src := Prs_Source{list = prs_github_list, detail = prs_github_detail, data = fake, gh = true}
	if fake != nil {
		src.gh_exec, src.gh_data = fake.exec, fake.data
	}
	return src
}

Prs_Github_Fake :: struct {
	exec: Gh_Exec,
	data: rawptr,
}

@(private = "file")
prs_gh :: proc(data: rawptr, call: Prs_Call) -> Gh {
	g := Gh{dir = call.root, repo = call.repo, pid = call.pid, stop = call.stop}
	if f := (^Prs_Github_Fake)(data); f != nil {
		g.exec, g.data = f.exec, f.data
	}
	return g
}

@(private = "file")
prs_gh_why :: proc(err: Gh_Error, allocator: runtime.Allocator) -> string {
	if len(err.message) > 0 {
		return err.message
	}
	return fmt.aprintf("GitHub: %v", err.kind, allocator = allocator)
}

prs_from_summary :: proc(s: Pr_Summary) -> Prs_Item {
	group := Prs_Group.Other
	switch s.group {
	case .Current_Branch:
		group = .Current_Branch
	case .Review_Requested:
		group = .Review_Requested
	case .Other:
	}
	return {
		group = group,
		number = s.number,
		title = s.title,
		author = s.author,
		url = s.url,
		state = s.state,
		draft = s.draft,
		updated_at = s.updated_at,
		head_ref = s.head_ref,
		head_oid = s.head_oid,
		base_ref = s.base_ref,
		base_oid = s.base_oid,
		cross_repo = s.cross_repo,
		head_repo = s.head_repo,
		review_decision = s.review_decision,
	}
}

@(private = "file")
prs_github_list :: proc(data: rawptr, call: Prs_Call, a: runtime.Allocator) -> (Prs_List, string) {
	g := prs_gh(data, call)
	l, err := pr_list(&g, a)
	if err.kind != .None {
		return {}, prs_gh_why(err, a)
	}
	out := Prs_List {
		repo = fmt.aprintf("%s/%s", l.repo.owner, l.repo.name, allocator = a),
		gh   = l.repo,
		prs  = make([]Prs_Item, len(l.prs), a),
		cut  = l.cut,
	}
	for s, i in l.prs {
		out.prs[i] = prs_from_summary(s)
	}
	return out, ""
}

@(private = "file")
prs_github_detail :: proc(data: rawptr, call: Prs_Call, number: int, a: runtime.Allocator) -> (Prs_Detail, string) {
	g := prs_gh(data, call)
	d, err := pr_detail(&g, number, a)
	if err.kind != .None {
		return {}, prs_gh_why(err, a)
	}
	return prs_detail_of(d, a), ""
}

// The overview's model of the service's PR (strings shared with `d`).
prs_detail_of :: proc(d: Pr_Detail, a: runtime.Allocator) -> Prs_Detail {
	out := Prs_Detail {
		summary       = prs_from_summary(d.summary),
		body          = d.body,
		created_at    = d.created_at,
		additions     = d.additions,
		deletions     = d.deletions,
		changed_files = d.changed_files,
		conversation  = make([]Prs_Post, len(d.conversation), a),
		threads       = len(d.threads),
		cut           = d.cut,
	}
	for t in d.threads {
		out.open_threads += 0 if t.resolved else 1
	}
	for p, i in d.conversation {
		out.conversation[i] = {
			review    = p.kind == .Review,
			author    = p.author,
			body      = p.body,
			at        = p.at,
			state     = p.state,
			commit    = p.commit,
			inline    = p.inline,
			minimized = p.minimized,
		}
	}
	return out
}
