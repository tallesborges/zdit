// genlang: reads syntax/languages.manifest and writes
//   syntax/languages_gen.odin  the Language enum, grammar table, and file-name rules
//   build/grammars.txt         `fetch` and `compile` lines for tools/deps.sh and build.sh
// Output depends only on the manifest, so the same manifest gives the same files.
//
// Usage (from the project root): odin run tools/genlang
package genlang

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

MANIFEST :: "syntax/languages.manifest"
OUT_ODIN :: "syntax/languages_gen.odin"
OUT_LIST :: "build/grammars.txt"

Repo :: struct {
	url, commit, tag: string,
}

Lang :: struct {
	name:       string, // manifest name: odin, markdown_inline
	line:       int,
	repo:       Repo,
	grammar:    string, // folder in the repo with src/
	includes:   [dynamic]string,
	symbol:     string,
	highlights: [dynamic]string, // in order; "<language>:<path>" is in that language's repo
	extra:      string, // local patterns appended to `highlights`
	precedence: string,
	symbols:    string,
	navigation: string,
	textobjects: string,
	extensions: [dynamic]string,
	files:      [dynamic]string,
	fences:     [dynamic]string,
	shebangs:   [dynamic]string,
	internal:   bool,
}

errors := 0

fail :: proc(line: int, format: string, args: ..any) {
	fmt.eprintf("%s:%d: ", MANIFEST, line)
	fmt.eprintfln(format, ..args)
	errors += 1
}

main :: proc() {
	data, err := os.read_entire_file(MANIFEST, context.allocator)
	if err != nil {
		fmt.eprintfln("genlang: cannot read %s", MANIFEST)
		os.exit(1)
	}
	runtime: Repo
	runtime_line := 0
	langs: [dynamic]Lang
	queries: [dynamic]Lang // `queries` repos: fetched for their query files, not compiled
	cur: ^Lang
	for raw, i in strings.split_lines(string(data)) {
		n := i + 1
		line := raw
		if h := strings.index_byte(line, '#'); h >= 0 {
			line = line[:h]
		}
		fields := strings.fields(line)
		if len(fields) == 0 {
			continue
		}
		key, vals := fields[0], fields[1:]
		indented := len(raw) > 0 && (raw[0] == '\t' || raw[0] == ' ')
		if !indented {
			switch key {
			case "runtime":
				if len(vals) < 3 || vals[0] != "tree-sitter" {
					fail(n, "runtime: want `runtime tree-sitter <url> <commit> [tag]`")
					continue
				}
				runtime = {vals[1], vals[2], vals[3] if len(vals) > 3 else ""}
				runtime_line = n
				check_commit(n, runtime.commit)
				cur = nil
			case "queries":
				if len(vals) < 3 || len(vals) > 4 || !valid_name(vals[0]) {
					fail(n, "queries: want `queries <name> <url> <commit> [tag]`")
					continue
				}
				append(&queries, Lang{name = vals[0], line = n, repo = {vals[1], vals[2], vals[3] if len(vals) > 3 else ""}})
				check_commit(n, vals[2])
				cur = nil
			case "language":
				if len(vals) != 1 || !valid_name(vals[0]) {
					fail(n, "language: want one name of lowercase letters, digits, and _")
					continue
				}
				for l in langs {
					if l.name == vals[0] {
						fail(n, "language %s is defined twice", vals[0])
					}
				}
				append(&langs, Lang{name = vals[0], line = n})
				cur = &langs[len(langs) - 1]
			case:
				fail(n, "unknown top-level key %q (keys of a language are indented)", key)
			}
			continue
		}
		if cur == nil {
			fail(n, "%q is not inside a `language` block", key)
			continue
		}
		one :: proc(n: int, key: string, vals: []string) -> string {
			if len(vals) != 1 {
				fail(n, "%s: want one value", key)
				return ""
			}
			return vals[0]
		}
		switch key {
		case "repo":
			if len(vals) < 2 || len(vals) > 3 {
				fail(n, "repo: want `repo <url> <commit> [tag]`")
				continue
			}
			cur.repo = {vals[0], vals[1], vals[2] if len(vals) > 2 else ""}
			check_commit(n, cur.repo.commit)
		case "grammar":
			cur.grammar = one(n, key, vals)
		case "include":
			append(&cur.includes, ..vals)
		case "symbol":
			cur.symbol = one(n, key, vals)
		case "highlights":
			if len(vals) == 0 {
				fail(n, "highlights: want one or more paths")
			}
			append(&cur.highlights, ..vals)
		case "extra_highlights":
			cur.extra = one(n, key, vals)
		case "precedence":
			cur.precedence = one(n, key, vals)
			if cur.precedence != "first" && cur.precedence != "last" {
				fail(n, "precedence: want first or last")
			}
		case "symbols":
			cur.symbols = one(n, key, vals)
		case "navigation":
			cur.navigation = one(n, key, vals)
		case "textobjects":
			cur.textobjects = one(n, key, vals)
		case "extensions":
			append(&cur.extensions, ..vals)
		case "files":
			append(&cur.files, ..vals)
		case "fences":
			append(&cur.fences, ..vals)
		case "shebangs":
			append(&cur.shebangs, ..vals)
		case "internal":
			cur.internal = true
		case:
			fail(n, "unknown key %q", key)
		}
	}
	if runtime_line == 0 {
		fail(1, "no `runtime tree-sitter` line")
	}
	check_langs(langs[:], queries[:])
	if errors > 0 {
		os.exit(1)
	}
	write_odin(langs[:], queries[:])
	write_list(runtime, langs[:], queries[:])
}

valid_name :: proc(s: string) -> bool {
	if len(s) == 0 || s[0] < 'a' || s[0] > 'z' {
		return false
	}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_') {
			return false
		}
	}
	return true
}

check_commit :: proc(n: int, c: string) {
	ok := len(c) == 40
	for ch in transmute([]u8)c {
		if !(ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'f') {
			ok = false
		}
	}
	if !ok {
		fail(n, "pin %q is not a full commit hash (40 hex digits)", c)
	}
}

check_langs :: proc(langs, queries: []Lang) {
	seen: map[string]string
	defer delete(seen)
	claim :: proc(seen: ^map[string]string, kind, name, lang: string, line: int) {
		k := fmt.aprintf("%s %s", kind, name)
		if prev, ok := seen[k]; ok && prev != lang {
			fail(line, "%s %q is claimed by %s and %s", kind, name, prev, lang)
		}
		seen[k] = lang
		for c in transmute([]u8)name {
			if c >= 'A' && c <= 'Z' {
				fail(line, "%s %q must be lowercase", kind, name)
				break
			}
		}
	}
	repos: map[string]string
	defer delete(repos)
	for q, i in queries {
		for o in langs {
			if o.name == q.name {
				fail(q.line, "queries %s has the name of a language", q.name)
			}
		}
		for o in queries[:i] {
			if o.name == q.name {
				fail(q.line, "queries %s is defined twice", q.name)
			}
		}
		if prev, ok := repos[q.repo.url]; ok && prev != q.repo.commit {
			fail(q.line, "queries %s pins %s at another commit than an earlier line", q.name, q.repo.url)
		}
		repos[q.repo.url] = q.repo.commit
	}
	for &l in langs {
		if len(l.repo.url) == 0 {
			fail(l.line, "language %s has no repo", l.name)
		}
		if prev, ok := repos[l.repo.url]; ok && prev != l.repo.commit {
			fail(l.line, "language %s pins %s at another commit than an earlier language", l.name, l.repo.url)
		}
		repos[l.repo.url] = l.repo.commit
		if !l.internal && (len(l.highlights) == 0 || len(l.precedence) == 0) {
			fail(l.line, "language %s needs `highlights` and `precedence` (or `internal`)", l.name)
		}
		if l.internal && (len(l.extensions) + len(l.files) + len(l.fences) + len(l.shebangs)) > 0 {
			fail(l.line, "language %s is internal: it cannot claim file names", l.name)
		}
		if len(l.symbol) == 0 {
			l.symbol = fmt.aprintf("tree_sitter_%s", l.name)
		}
		if len(l.symbols) > 0 && !os.exists(l.symbols) {
			fail(l.line, "symbols query %s does not exist", l.symbols)
		}
		if len(l.navigation) > 0 && !os.exists(l.navigation) {
			fail(l.line, "navigation query %s does not exist", l.navigation)
		}
		if len(l.navigation) > 0 && len(l.symbols) == 0 {
			fail(l.line, "language %s: `navigation` needs `symbols` (gd uses the gs declarations)", l.name)
		}
		if len(l.textobjects) > 0 && !os.exists(l.textobjects) {
			fail(l.line, "textobjects query %s does not exist", l.textobjects)
		}
		for h in l.highlights {
			if i := strings.index_byte(h, ':'); i >= 0 {
				other := h[:i]
				found := false
				for o in langs {
					found |= o.name == other
				}
				for o in queries {
					found |= o.name == other
				}
				if !found {
					fail(l.line, "highlights %q: no language or queries %s in this manifest", h, other)
				}
			}
		}
		if len(l.extra) > 0 {
			if !os.exists(l.extra) {
				fail(l.line, "extra_highlights query %s does not exist", l.extra)
			}
			if len(l.highlights) == 0 {
				fail(l.line, "language %s: extra_highlights needs highlights", l.name)
			}
		}
		for e in l.extensions {
			claim(&seen, "extension", e, l.name, l.line)
		}
		for e in l.files {
			claim(&seen, "file", e, l.name, l.line)
		}
		for e in l.fences {
			claim(&seen, "fence", e, l.name, l.line)
		}
		for e in l.shebangs {
			claim(&seen, "shebang", e, l.name, l.line)
		}
	}
}

// odin -> Odin, markdown_inline -> Markdown_Inline
enum_name :: proc(name: string) -> string {
	b := strings.builder_make()
	up := true
	for c in transmute([]u8)name {
		if c == '_' {
			strings.write_byte(&b, '_')
			up = true
			continue
		}
		strings.write_byte(&b, c - 32 if up && c >= 'a' && c <= 'z' else c)
		up = false
	}
	return strings.to_string(b)
}

// third_party folder for a repo: the last path part of the URL, without .git.
checkout :: proc(url: string) -> string {
	s := strings.trim_suffix(url, "/")
	s = strings.trim_suffix(s, ".git")
	return s[strings.last_index_byte(s, '/') + 1:]
}

// A `highlights` entry: a path in the language's own repo, or "<name>:<path>" in the
// repo of another language (TypeScript reuses the JavaScript query) or of a `queries`
// line (C++ and Objective-C start with the C query).
highlight_path :: proc(langs, queries: []Lang, l: Lang, h: string) -> string {
	if i := strings.index_byte(h, ':'); i >= 0 {
		for o in langs {
			if o.name == h[:i] {
				return repo_path(o, h[i + 1:])
			}
		}
		for o in queries {
			if o.name == h[:i] {
				return repo_path(o, h[i + 1:])
			}
		}
	}
	return repo_path(l, h)
}

repo_path :: proc(l: Lang, rel: string) -> string {
	return fmt.aprintf("../third_party/%s/%s", checkout(l.repo.url), rel)
}

write_odin :: proc(langs, queries: []Lang) {
	b := strings.builder_make()
	w :: fmt.sbprintf
	w(&b, "// Generated by tools/genlang from %s. Do not edit; ./build.sh regenerates it.\n", MANIFEST)
	w(&b, "package syntax\n\n")
	w(&b, "Language :: enum u8 {{\n\tNone,\n")
	for l in langs {
		w(&b, "\t%s,%s\n", enum_name(l.name), " // internal" if l.internal else "")
	}
	w(&b, "}}\n\n")
	w(&b, "foreign import grammars \"../build/libzdit_ts.a\"\n\n")
	w(&b, "@(default_calling_convention = \"c\")\nforeign grammars {{\n")
	for l in langs {
		w(&b, "\t%s :: proc() -> ^TS_Language ---\n", l.symbol)
	}
	w(&b, "}}\n\n")
	w(&b, "@(private)\nLANGS := [Language]Lang_Info {{\n\t.None = {{}},\n")
	for l in langs {
		w(&b, "\t.%s = {{\n\t\tlanguage = %s,\n", enum_name(l.name), l.symbol)
		if len(l.highlights) > 0 {
			// The queries in manifest order, then the local extra patterns, joined into
			// one query (as tree-sitter.json `highlights` lists do upstream).
			parts: [dynamic]string
			for h in l.highlights {
				append(&parts, fmt.aprintf("#load(%q, string)", highlight_path(langs, queries, l, h)))
			}
			if len(l.extra) > 0 {
				append(&parts, fmt.aprintf("#load(%q, string)", fmt.aprintf("../%s", l.extra)))
			}
			w(&b, "\t\tquery = %s,\n", strings.join(parts[:], " + \"\\n\" + "))
		}
		if l.precedence == "first" {
			w(&b, "\t\tprecedence = .First_Wins,\n")
		} else if l.precedence == "last" {
			w(&b, "\t\tprecedence = .Last_Wins,\n")
		}
		if len(l.symbols) > 0 {
			w(&b, "\t\tsymbols = #load(%q, string),\n", fmt.aprintf("../%s", l.symbols))
		}
		if len(l.navigation) > 0 {
			w(&b, "\t\tnavigation = #load(%q, string),\n", fmt.aprintf("../%s", l.navigation))
		}
		if len(l.textobjects) > 0 {
			w(&b, "\t\ttextobjects = #load(%q, string),\n", fmt.aprintf("../%s", l.textobjects))
		}
		w(&b, "\t}},\n")
	}
	w(&b, "}}\n\n")
	table :: proc(b: ^strings.Builder, name, doc: string, langs: []Lang, pick: proc(l: Lang) -> []string) {
		pairs: [dynamic][2]string
		for l in langs {
			for v in pick(l) {
				append(&pairs, [2]string{v, enum_name(l.name)})
			}
		}
		slice.sort_by(pairs[:], proc(a, b: [2]string) -> bool {return a[0] < b[0]})
		fmt.sbprintf(b, "// %s\n@(private)\n%s := []Name_Language {{\n", doc, name)
		for p in pairs {
			fmt.sbprintf(b, "\t{{%q, .%s}},\n", p[0], p[1])
		}
		fmt.sbprintf(b, "}}\n\n")
	}
	table(&b, "EXTENSIONS", "File extensions, lowercase, without the dot.", langs, proc(l: Lang) -> []string {return l.extensions[:]})
	table(&b, "FILE_NAMES", "Exact file names (dotfiles).", langs, proc(l: Lang) -> []string {return l.files[:]})
	table(&b, "SHEBANGS", "#! interpreter names, for files without an extension.", langs, proc(l: Lang) -> []string {return l.shebangs[:]})
	table(&b, "FENCES", "Markdown code fence names, lowercase.", langs, proc(l: Lang) -> []string {return l.fences[:]})
	write_if_changed(OUT_ODIN, strings.to_string(b))
}

write_list :: proc(runtime: Repo, langs, queries: []Lang) {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# Generated by tools/genlang from %s.\n", MANIFEST)
	fmt.sbprintf(&b, "# fetch <folder in third_party> <url> <commit>\n# compile <object name> <src folder> [include folders...]\n")
	fmt.sbprintf(&b, "fetch tree-sitter %s %s\n", runtime.url, runtime.commit)
	done: map[string]bool
	defer delete(done)
	for l in langs {
		c := checkout(l.repo.url)
		if !done[c] {
			done[c] = true
			fmt.sbprintf(&b, "fetch %s %s %s\n", c, l.repo.url, l.repo.commit)
		}
	}
	for q in queries {
		c := checkout(q.repo.url)
		if !done[c] {
			done[c] = true
			fmt.sbprintf(&b, "fetch %s %s %s\n", c, q.repo.url, q.repo.commit)
		}
	}
	fmt.sbprintf(&b, "runtime runtime-%s\n", runtime.commit[:12])
	for l in langs {
		c := checkout(l.repo.url)
		src := fmt.aprintf("third_party/%s/src", c) if len(l.grammar) == 0 else fmt.aprintf("third_party/%s/%s/src", c, l.grammar)
		fmt.sbprintf(&b, "compile %s-%s %s", l.name, l.repo.commit[:12], src)
		for inc in l.includes {
			fmt.sbprintf(&b, " third_party/%s/%s", c, inc)
		}
		fmt.sbprintf(&b, "\n")
	}
	_ = os.make_directory_all("build")
	write_if_changed(OUT_LIST, strings.to_string(b))
}

// Keeps the file (and its time stamp) when the content is the same.
write_if_changed :: proc(path, content: string) {
	if old, err := os.read_entire_file(path, context.allocator); err == nil && string(old) == content {
		return
	}
	if os.write_entire_file(path, content) != nil {
		fmt.eprintfln("genlang: cannot write %s", path)
		os.exit(1)
	}
	fmt.printfln("genlang: wrote %s", path)
}
