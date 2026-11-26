package main

import "core:fmt"
import "core:time"

import nav "../navcore"
import "../perf"
import "../syntax"

// --bench: headless timings for the file list, fuzzy matching, tree build, the project
// symbol index, and file loads.
run_bench :: proc(app: ^nav.App) -> int {
	for !app.files_done {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	fl := &app.files
	if app.snap == nil {
		fmt.eprintfln("zdit: %s", fl.error)
		return 1
	}
	paths := app.snap.paths
	source := "directory walk (not a Git folder)" if fl.walked else "git ls-files"
	fmt.printfln("file list: %d paths from %s; first list %.1f ms, complete %.1f ms", len(paths), source, fl.cached_ms, fl.total_ms)
	if fl.truncated {
		fmt.printfln("  stopped at %d files", nav.MAX_WALK_FILES)
	}

	t0 := perf.now()
	snap := nav.snapshot_make({nav.snapshot_bytes(app.snap)})
	t1 := perf.now()
	fmt.printfln("snapshot build (file list thread), incl. tree nodes: %d nodes, %.2f ms", len(snap.nodes), (t1 - t0) * 1000)
	tree: nav.Tree
	nav.tree_build(&tree, snap)
	fmt.printfln("tree view swap (main thread): %.3f ms", (perf.now() - t1) * 1000)
	nav.tree_destroy(&tree)
	nav.snapshot_destroy(snap)

	matches: [dynamic]nav.Match
	defer delete(matches)
	for q in ([]string{"s", "src", "main", "readme", "test", "zzzz"}) {
		best := max(f64)
		for _ in 0 ..< 5 {
			t := perf.now()
			nav.fuzzy_filter(app.snap, nil, q, &matches)
			best = min(best, (perf.now() - t) * 1000)
		}
		fmt.printfln("full scan %-7s %d hits, best of 5: %.3f ms", q, len(matches), best)
	}
	// Typing in the picker: each keystroke narrows the previous result.
	for q in ([]string{"main", "readme", "srcutil"}) {
		nav.open_picker(app)
		fmt.printf("typing %-8s", q)
		for r in q {
			t := perf.now()
			nav.handle_event(app, r)
			fmt.printf(" %.3f", (perf.now() - t) * 1000)
		}
		fmt.println(" ms per key")
		nav.handle_event(app, nav.Key.Escape)
	}

	// Project symbol index (worker threads), then typing in the panel (UI thread).
	nav.open_project_symbols(app)
	ps := &app.psym
	first_ms := -1.0
	t_index := perf.now()
	for !nav.psym_idle(app) {
		nav.app_tick(app)
		if first_ms < 0 && len(ps.files) > 0 {
			first_ms = (perf.now() - t_index) * 1000
		}
		time.sleep(time.Millisecond)
	}
	fmt.printfln("project symbols: %d in %d files (skipped: %d over 8 MiB, %d too slow); first results %.0f ms, complete %.0f ms",
		ps.entries, len(ps.files), ps.too_large, ps.too_slow, first_ms, (perf.now() - t_index) * 1000)
	for q in ([]string{"init", "parse", "newbuf", "zzzz"}) {
		fmt.printf("typing %-8s", q)
		worst := 0.0
		for r in q {
			t := perf.now()
			nav.handle_event(app, r)
			ms := (perf.now() - t) * 1000
			worst = max(worst, ms)
			fmt.printf(" %.2f", ms)
		}
		fmt.printfln(" ms per key (%d matches)", nav.psym_match_count(app))
		for _ in q {
			nav.handle_event(app, nav.Key.Backspace)
		}
	}
	nav.handle_event(app, nav.Key.Escape)

	total_bytes := 0
	total_ms, worst_ms: f64
	worst_path: string
	opened := 0
	for p in paths {
		t := perf.now()
		d, ok := nav.doc_load(app.root, p)
		ms := (perf.now() - t) * 1000
		if !ok {
			continue
		}
		opened += 1
		total_bytes += len(d.text)
		total_ms += ms
		if ms > worst_ms {
			worst_ms = ms
			worst_path = p
		}
		nav.doc_destroy(d)
	}
	fmt.printfln("load + line index: %d files, %.1f MB, total %.1f ms, avg %.3f ms, worst %.3f ms (%s)",
		opened, f64(total_bytes) / 1e6, total_ms, total_ms / f64(max(opened, 1)), worst_ms, worst_path)

	// Syntax highlighting (runs on the highlighter thread in the app).
	ctx: syntax.Context
	defer syntax.context_destroy(&ctx)
	Lang_Stat :: struct {
		files, failed, spans, bytes: int,
		total, worst:                f64,
		worst_path:                  string,
	}
	stats: [syntax.Language]Lang_Stat
	for p in paths {
		lang := syntax.language_for_path(p) // by name only: extensionless scripts are skipped
		if lang == .None {
			continue
		}
		d, ok := nav.doc_load(app.root, p)
		if !ok {
			continue
		}
		t := perf.now()
		spans := syntax.highlight(&ctx, d.text, lang)
		ms := (perf.now() - t) * 1000
		free_all(context.temp_allocator)
		st := &stats[lang]
		st.files += 1
		st.bytes += len(d.text)
		st.spans += len(spans)
		if spans == nil && len(d.text) > 0 {
			st.failed += 1
		}
		st.total += ms
		if ms > st.worst {
			st.worst = ms
			delete(st.worst_path)
			st.worst_path = fmt.aprintf("%s (%d KB)", p, len(d.text) / 1024)
		}
		delete(spans)
		nav.doc_destroy(d)
	}
	for st, lang in stats {
		if st.files == 0 {
			continue
		}
		fmt.printfln("highlight %-8v %d files, %.1f MB, %d spans, no spans: %d; total %.0f ms, avg %.2f ms, worst %.1f ms %s",
			lang, st.files, f64(st.bytes) / 1e6, st.spans, st.failed, st.total, st.total / f64(st.files), st.worst, st.worst_path)
		delete(st.worst_path)
	}
	return 0
}
