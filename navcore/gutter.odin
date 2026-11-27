package navcore

import "core:slice"
import "core:time"

// The Git gutter: every changed place of the open file, marked next to its line
// numbers, from the moment it is opened, with the Git sidebar shown or hidden. Added
// lines, changed lines, and the place where lines were removed have their own marks;
// a staged change (index vs HEAD) is marked dimmer, and when unstaged edits make its
// place in the working tree only near (Change_Hunk.exact), only that line is marked.
//
// The marks come from the same Git read as the sidebar and ]c (changes.odin): showing a
// file or the folder tree (its status colors) in a Git folder starts one read when none
// was made, and from then on it is kept fresh as files and the index change while one
// of them is shown, as for the sidebar. Showing another file runs no git. A file changed on disk after the read began shows no marks until the
// next read (their lines may be off), and a commit's diff (a History document), a file
// outside Git, and a clean file show none.

Gutter_Kind :: enum u8 {
	Added,
	Modified,
	Removed,
}

Gutter_Mark :: struct {
	kind:   Gutter_Kind,
	first:  int, // 0-based lines, inclusive. Removed: the lines went below `first` (-1: above line 0)
	last:   int,
	staged: bool, // staged only (index vs HEAD)
	approx: bool, // a staged change whose working-tree place is near, not exact
}

Change_Gutter :: struct {
	follow: bool, // a file or the tree was shown in a Git folder: keep the changes fresh while one is
	doc:    ^Document, // the marks below are for this document and this read
	result: ^Changes_Result,
	marks:  [dynamic]Gutter_Mark,
	builds: int, // times the marks were made (tests and diagnostics)
}

@(private)
gutter_destroy :: proc(g: ^Change_Gutter) {
	delete(g.marks)
	g^ = {}
}

// Called each frame: the first file shown in a Git folder starts the changes read.
@(private)
gutter_tick :: proc(app: ^App) {
	g := &app.gutter
	if !app.has_files || !app.files_done || app.files.walked {
		return
	}
	d := app.doc
	if (d == nil || d.git_view) && !app.tree_shown {
		return
	}
	g.follow = true
	c := &app.changes
	if c.job == nil && (c.result == nil || c.dirty) {
		changes_refresh(app) // the first file, or the first one shown after changes
	}
}

// The marks of `d`, the open file, sorted with the staged ones first (the unstaged
// ones are drawn over them). Empty when there is nothing to mark or the marks would
// be out of date.
gutter_marks :: proc(app: ^App, d: ^Document) -> []Gutter_Mark {
	g := &app.gutter
	r := app.changes.result
	if d == nil || d != app.doc || d.git_view || d.missing || d.binary || !app.has_files || r == nil || len(r.error) > 0 && len(r.files) == 0 {
		return nil
	}
	if d.reloaded && time.tick_diff(app.changes.result_started, d.born) > 0 {
		return nil // changed on disk after the read began: wait for the next
	}
	if g.doc == d && g.result == r {
		return g.marks[:]
	}
	g.doc, g.result = d, r
	g.builds += 1
	clear(&g.marks)
	n := line_count(d)
	for f in r.files {
		if f.path != d.path || f.status == .Deleted {
			continue
		}
		if f.section == .Untracked {
			if len(d.text) > 0 {
				append(&g.marks, Gutter_Mark{kind = .Added, first = 0, last = n - 1})
			}
			continue
		}
		for h in r.hunks[f.first_hunk:][:f.hunks] {
			m := Gutter_Mark{staged = f.section == .Staged, approx = !h.exact}
			switch {
			case h.new_count == 0:
				m.kind = .Removed
				m.first = clamp(h.line - 1, 0, n - 1) if h.new_start > 0 else -1
				m.last = m.first
			case:
				m.kind = .Added if h.old_count == 0 else .Modified
				m.first = clamp(h.line - 1, 0, n - 1)
				m.last = m.first if !h.exact else clamp(m.first + max(h.span, 1) - 1, m.first, n - 1)
			}
			append(&g.marks, m)
		}
	}
	slice.stable_sort_by(g.marks[:], proc(a, b: Gutter_Mark) -> bool {
		return a.staged && !b.staged
	})
	return g.marks[:]
}
