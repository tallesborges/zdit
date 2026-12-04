// Names in one file for gd (go to declaration) and gr (list uses): two Tree-sitter
// queries over one parse. Not a language server: names match by text, and scopes are
// syntax nodes, so this is a good guess, not name resolution.
//
// The declarations of the gs list (the @name of the symbols query) count as
// declarations for the whole file (impl blocks excepted). The navigation query
// (`navigation` in syntax/languages.manifest, syntax/queries/<lang>-navigation.scm)
// adds the rest with these captures:
//   @local[.var]       a name declared for the rest of its innermost @scope; wins over
//                      a gs declaration of the same node (a function in a function)
//   @after             with @local: the local is visible from the end of this node
//                      (`let x = x + 1` uses the outer x on the right)
//   @local.hoisted     a local of the @scope around its innermost one, visible in all
//                      of it: the name of a function declared in a block (TypeScript),
//                      whose own node is a @scope too
//   @definition[.var]  a name declared for the whole file that gs does not list
//   @global            a name declared for the whole file, also when a @local pattern
//                      matches it: a gs declaration if gs lists it, else @definition
//                      (a TypeScript namespace or `declare global` body)
//   @member            a field or variant, reached through @reference.member uses only;
//                      right after `=` it is a value, so a use (Odin `A = LIMIT`)
//   @member.implicit   a member that plain uses reach too (Swift and Kotlin properties:
//                      `x` for `self.x`): see implicit_targets
// A node that is both @local and @member (a TypeScript constructor parameter property,
// `private r`) is a local that member uses (this.r) reach too: see Nav_Name.field.
//   @scope             a node that limits @local names (block, function, ...)
//   @ambient, @block   a local whose @scope is a @block inside an @ambient node is
//                      file-level, as @global (a TypeScript `declare namespace` body,
//                      at any depth)
//   @reference[.var]   a name that may be a use; declaration names are dropped
//   @reference.member  a name that is never a local: after `.`, a path segment
//                      (a::b), or a struct literal key
// `.var` is the only namespace: Bash variables, apart from functions and commands.
// Predicates: #match? and #not-match? (regular expressions on a capture's text); others
// are ignored.
// Comments and strings are skipped because the grammars have no name nodes in them.
package syntax

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:text/regex"
import "core:time"

// In order of strength: when one node has two captures, the first one here wins.
Nav_Decl :: enum u8 {
	None, // a use
	Local,
	Global, // in the gs list
	Member,
	Definition,
}

Nav_Name :: struct {
	start, end: u32,
	decl:       Nav_Decl,
	member:     bool, // a use that is never a local (@reference.member)
	implicit:   bool, // Member: plain uses reach it too (@member.implicit)
	field:      bool, // Local: also a @member, so member uses reach it
	hoisted:    bool, // Local: @local.hoisted
	listed:     bool, // in the gs list (sym is its kind), whatever won the range
	pinned:     bool, // @global
	ns:         u8, // 0, or 1 for `.var`
	sym:        Symbol_Kind, // for Global: the gs kind
	scope:      i32, // innermost @scope that holds the name, or -1
	vis:        u32, // Local: visible from here (start, or the end of its @after node)
}

Nav_Index :: struct {
	names:  []Nav_Name, // sorted by start; one per range
	scopes: [][2]u32, // start, end
}

@(private)
Nav_Role :: enum u8 {
	None,
	Local,
	Local_Hoisted,
	Global,
	Definition,
	Member,
	Member_Implicit,
	Scope,
	Ambient,
	Block,
	After,
	Reference,
	Reference_Member,
}

@(private)
Nav_Lang :: struct {
	loaded: bool,
	query:  ^TS_Query,
	roles:  []Nav_Role, // by capture id
	ns:     []u8, // by capture id
	preds:  [][]Nav_Pred, // by pattern
}

@(private)
Nav_Pred :: struct {
	capture: u32,
	re:      regex.Regular_Expression,
	negate:  bool,
}

// Whether gd and gr support `lang`.
navigation_supported :: proc(lang: Language) -> bool {
	return len(LANGS[lang].navigation) > 0 && symbols_supported(lang)
}

// Whether a name in an `a` file can refer to a declaration in a `b` file (gR): the
// same language, or TypeScript and TSX, which import from each other.
navigation_shares_names :: proc(a, b: Language) -> bool {
	ts :: proc(l: Language) -> bool {return l == .Typescript || l == .Tsx}
	return a == b || (ts(a) && ts(b))
}

@(private)
nav_lang :: proc(ctx: ^Symbol_Context, lang: Language) -> ^Nav_Lang {
	nl := &ctx.nav[lang]
	if nl.loaded {
		return nl if nl.query != nil else nil
	}
	nl.loaded = true
	src := LANGS[lang].navigation
	if len(src) == 0 || LANGS[lang].language == nil {
		return nil
	}
	nl.query = shared_query(.Navigation, lang, src)
	if nl.query == nil {
		return nil
	}
	n := ts_query_capture_count(nl.query)
	nl.roles = make([]Nav_Role, n)
	nl.ns = make([]u8, n)
	for id in 0 ..< n {
		name := capture_name(nl.query, id)
		ns := u8(0)
		if strings.has_suffix(name, ".var") {
			ns = 1
			name = name[:len(name) - len(".var")]
		}
		nl.ns[id] = ns
		switch name {
		case "local":
			nl.roles[id] = .Local
		case "local.hoisted":
			nl.roles[id] = .Local_Hoisted
		case "global":
			nl.roles[id] = .Global
		case "definition":
			nl.roles[id] = .Definition
		case "member":
			nl.roles[id] = .Member
		case "member.implicit":
			nl.roles[id] = .Member_Implicit
		case "scope":
			nl.roles[id] = .Scope
		case "ambient":
			nl.roles[id] = .Ambient
		case "block":
			nl.roles[id] = .Block
		case "after":
			nl.roles[id] = .After
		case "reference":
			nl.roles[id] = .Reference
		case "reference.member":
			nl.roles[id] = .Reference_Member
		}
	}
	nl.preds = match_preds(nl.query)
	return nl
}

// The #match? and #not-match? predicates of each pattern of `q` (others are ignored).
@(private)
match_preds :: proc(q: ^TS_Query) -> [][]Nav_Pred {
	preds := make([][]Nav_Pred, ts_query_pattern_count(q))
	for pi in 0 ..< u32(len(preds)) {
		count: u32
		steps := ts_query_predicates_for_pattern(q, pi, &count)
		list: [dynamic]Nav_Pred
		start := u32(0)
		for k in 0 ..< count {
			if steps[k].type != .Done {
				continue
			}
			st := steps[start:k]
			start = k + 1
			if len(st) != 3 || st[0].type != .String || st[1].type != .Capture || st[2].type != .String {
				continue
			}
			op := query_string(q, st[0].value_id)
			if op != "match?" && op != "not-match?" {
				continue
			}
			if re, err := regex.create(query_string(q, st[2].value_id)); err == nil {
				append(&list, Nav_Pred{st[1].value_id, re, op == "not-match?"})
			}
		}
		preds[pi] = list[:]
	}
	return preds
}

@(private)
match_preds_destroy :: proc(preds: [][]Nav_Pred) {
	for ps in preds {
		for p in ps {
			regex.destroy(p.re)
		}
		delete(ps)
	}
	delete(preds)
}

@(private)
nav_preds_pass :: proc(nl: ^Nav_Lang, m: ^TS_Query_Match, text: []u8) -> bool {
	return match_preds_pass(nl.preds, m, text)
}

@(private)
match_preds_pass :: proc(preds: [][]Nav_Pred, m: ^TS_Query_Match, text: []u8) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // regex.match allocates per call
	for p in preds[m.pattern_index] {
		node, found := capture_node(m, p.capture)
		if !found {
			continue
		}
		_, ok := regex.match(p.re, node_text(text, node), context.temp_allocator, context.temp_allocator)
		if ok == p.negate {
			return false
		}
	}
	return true
}

nav_index_destroy :: proc(idx: ^Nav_Index, allocator := context.allocator) {
	delete(idx.names, allocator)
	delete(idx.scopes, allocator)
	idx^ = {}
}

// Parses `text` once and collects its names and scopes. ok is false for languages
// without a navigation query, inputs over MAX_BYTES, and setup failures, and when the
// queries ran out of ctx.budget (then ctx.timed_out is set).
navigation :: proc(ctx: ^Symbol_Context, text: []u8, lang: Language, allocator := context.allocator) -> (idx: Nav_Index, ok: bool) {
	if len(text) > MAX_BYTES || !navigation_supported(lang) {
		return {}, false
	}
	ctx.timed_out = false
	if ctx.budget > 0 {
		ctx.deadline = time.tick_add(time.tick_now(), ctx.budget)
	}
	sl := symbol_lang(ctx, lang)
	nl := nav_lang(ctx, lang)
	if sl == nil || nl == nil {
		return {}, false
	}
	if len(text) == 0 {
		return {make([]Nav_Name, 0, allocator), make([][2]u32, 0, allocator)}, true
	}
	tree := symbol_parse(sl, text)
	if tree == nil {
		return {}, false
	}
	defer ts_tree_delete(tree)

	raw := make([dynamic]Nav_Name, context.temp_allocator)
	scopes := make([dynamic][2]u32, context.temp_allocator)
	ambients := make([dynamic][2]u32, context.temp_allocator)
	blocks := make(map[[2]u32]bool, allocator = context.temp_allocator)
	for s in collect_symbols(ctx, sl, tree, text, lang, context.temp_allocator) {
		if s.kind != .Impl && s.kind != .Heading {
			append(&raw, Nav_Name{start = s.name_start, end = s.name_end, decl = .Global, sym = s.kind, listed = true, scope = -1})
		}
	}
	ts_query_cursor_set_byte_range(ctx.cursor, 0, u32(len(text)))
	opts := TS_Query_Cursor_Options{payload = ctx, progress_callback = symbols_progress}
	if ctx.budget > 0 {
		ts_query_cursor_exec_with_options(ctx.cursor, nl.query, ts_tree_root_node(tree), &opts)
	} else {
		ts_query_cursor_exec(ctx.cursor, nl.query, ts_tree_root_node(tree))
	}
	m: TS_Query_Match
	for ts_query_cursor_next_match(ctx.cursor, &m) {
		if len(nl.preds[m.pattern_index]) > 0 && !nav_preds_pass(nl, &m, text) {
			continue
		}
		after := u32(0)
		for i in 0 ..< int(m.capture_count) {
			if nl.roles[m.captures[i].index] == .After {
				after = ts_node_end_byte(m.captures[i].node)
			}
		}
		for i in 0 ..< int(m.capture_count) {
			c := m.captures[i]
			a, b := ts_node_start_byte(c.node), ts_node_end_byte(c.node)
			n := Nav_Name{start = a, end = b, ns = nl.ns[c.index], scope = -1, vis = a}
			switch nl.roles[c.index] {
			case .None, .After:
				continue
			case .Scope:
				append(&scopes, [2]u32{a, b})
				continue
			case .Ambient:
				append(&ambients, [2]u32{a, b})
				continue
			case .Block:
				blocks[{a, b}] = true
				continue
			case .Local, .Local_Hoisted:
				n.decl = .Local
				n.vis = max(a, after)
				n.hoisted = nl.roles[c.index] == .Local_Hoisted
			case .Definition:
				n.decl = .Definition
			case .Global:
				n.pinned = true
			case .Member, .Member_Implicit:
				n.decl = .Member
				n.implicit = nl.roles[c.index] == .Member_Implicit
				if after_equals(text, a) {
					n.decl, n.implicit = .None, false // a value: A = LIMIT
				}
			case .Reference:
			case .Reference_Member:
				n.member = true
			}
			if b > a && !(b - a == 1 && text[a] == '_') {
				append(&raw, n)
			}
		}
	}
	if ctx.timed_out {
		return {}, false
	}
	slice.sort_by(raw[:], proc(x, y: Nav_Name) -> bool {
		if x.start != y.start {
			return x.start < y.start
		}
		return x.end < y.end
	})
	// One name per range: a declaration wins over a use (in Nav_Decl order), and the
	// declaration's namespace is kept. A local captured twice (with and without @after)
	// is visible from the later offset. A local that is a plain @member too is a field.
	// @global wins over all: a gs declaration, else a @definition.
	names := make([dynamic]Nav_Name, 0, len(raw), allocator)
	for n in raw {
		if len(names) > 0 {
			last := &names[len(names) - 1]
			if last.start == n.start && last.end == n.end {
				last.member |= n.member
				last.pinned |= n.pinned
				if n.listed {
					last.listed, last.sym = true, n.sym
				}
				field := last.field || n.field
				field |= (n.decl == .Local && last.decl == .Member && !last.implicit) || (n.decl == .Member && !n.implicit && last.decl == .Local)
				if n.decl != .None && (last.decl == .None || n.decl < last.decl) {
					last.decl, last.ns, last.vis, last.implicit, last.hoisted = n.decl, n.ns, n.vis, n.implicit, n.hoisted
				} else if n.decl == .Local && last.decl == .Local {
					last.vis = max(last.vis, n.vis)
					last.hoisted |= n.hoisted
				} else if n.decl == .Member && last.decl == .Member {
					last.implicit |= n.implicit
				}
				last.field = field && last.decl == .Local
				continue
			}
		}
		append(&names, n)
	}
	for &n in names {
		if n.pinned {
			n.decl = .Global if n.listed else .Definition
			n.hoisted, n.field, n.implicit, n.vis = false, false, false, n.start
		}
	}
	// Innermost scope of each name: scopes nest, so a stack sweep over sorted starts.
	slice.sort_by(scopes[:], proc(x, y: [2]u32) -> bool {
		if x[0] != y[0] {
			return x[0] < y[0]
		}
		return x[1] > y[1]
	})
	out_scopes := make([][2]u32, len(scopes), allocator)
	copy(out_scopes, scopes[:])
	stack := make([dynamic]i32, context.temp_allocator)
	next := 0
	for &n in names {
		for next < len(out_scopes) && out_scopes[next][0] <= n.start {
			for len(stack) > 0 && out_scopes[stack[len(stack) - 1]][1] <= out_scopes[next][0] {
				pop(&stack)
			}
			append(&stack, i32(next))
			next += 1
		}
		for len(stack) > 0 && out_scopes[stack[len(stack) - 1]][1] <= n.start {
			pop(&stack)
		}
		if len(stack) > 0 {
			n.scope = stack[len(stack) - 1]
		}
		if n.decl == .Local && n.hoisted {
			// The scope around the declaration's own, from its start.
			n.scope = stack[len(stack) - 2] if len(stack) > 1 else -1
			n.vis = out_scopes[n.scope][0] if n.scope >= 0 else 0
		}
	}
	if len(ambients) > 0 {
		// One sweep: names and ambient ranges by start; a name is inside one when it
		// starts before the furthest end of the ranges that start at or before it.
		slice.sort_by(ambients[:], proc(x, y: [2]u32) -> bool {return x[0] < y[0]})
		next_amb, cover := 0, u32(0)
		for &n in names {
			for next_amb < len(ambients) && ambients[next_amb][0] <= n.start {
				cover = max(cover, ambients[next_amb][1])
				next_amb += 1
			}
			if n.decl != .Local || n.scope < 0 || n.start >= cover || !blocks[out_scopes[n.scope]] {
				continue
			}
			n.decl = .Global if n.listed else .Definition
			n.pinned, n.hoisted, n.field, n.vis = true, false, false, n.start
		}
	}
	return {names[:], out_scopes}, true
}

// Whether the text before `pos` (spaces skipped) is a lone `=`.
@(private)
after_equals :: proc(text: []u8, pos: u32) -> bool {
	p := int(pos)
	for p > 0 && (text[p - 1] == ' ' || text[p - 1] == '\t') {
		p -= 1
	}
	if p == 0 || text[p - 1] != '=' {
		return false
	}
	return p < 2 || !strings.contains_rune("=!<>:+-*/%&|^", rune(text[p - 2]))
}

nav_text :: proc(idx: Nav_Index, text: []u8, i: int) -> string {
	n := idx.names[i]
	return string(text[n.start:n.end])
}

// The name under `pos`; else, like Vim's gd, the first name after it on the same line.
// -1 when there is none.
nav_name_at :: proc(idx: Nav_Index, text: []u8, pos: int) -> int {
	names := idx.names
	// The last name that starts at or before `pos`.
	lo, hi := 0, len(names)
	for lo < hi {
		mid := (lo + hi) / 2
		if int(names[mid].start) <= pos {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo > 0 && pos < int(names[lo - 1].end) {
		return lo - 1
	}
	if lo < len(names) {
		line_end := pos
		for line_end < len(text) && text[line_end] != '\n' {
			line_end += 1
		}
		if int(names[lo].start) < line_end {
			return lo
		}
	}
	return -1
}

// Names with the same text and namespace as `i`, in file order (temp allocator).
@(private)
same_names :: proc(idx: Nav_Index, text: []u8, i: int) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	for _, j in idx.names {
		if same_name(idx, text, i, j) {
			append(&out, j)
		}
	}
	return out[:]
}

@(private)
same_name :: proc(idx: Nav_Index, text: []u8, i, j: int) -> bool {
	a, b := idx.names[i], idx.names[j]
	return a.ns == b.ns && a.end - a.start == b.end - b.start && string(text[a.start:a.end]) == string(text[b.start:b.end])
}

// For each name in `same` (same text, file order): the @local it refers to, or -1.
// One pass: a local becomes visible at its `vis` offset, inside its scope; a use refers
// to the visible one in the innermost scope, then the latest. Member uses never refer
// to a local; declarations map to themselves when they are locals.
@(private)
resolve_locals :: proc(idx: Nav_Index, same: []int) -> []int {
	Event :: struct {
		pos:   u32,
		local: bool, // a local becoming visible (before a use at the same offset)
		k:     int, // index into `same`
	}
	events := make([dynamic]Event, 0, len(same), context.temp_allocator)
	any_local := false
	for j, k in same {
		n := idx.names[j]
		if n.decl == .Local {
			append(&events, Event{n.vis, true, k})
			any_local = true
		}
		if n.decl == .None {
			append(&events, Event{n.start, false, k})
		}
	}
	out := make([]int, len(same), context.temp_allocator)
	for &o, k in out {
		o = same[k] if idx.names[same[k]].decl == .Local else -1
	}
	if !any_local {
		return out
	}
	slice.sort_by(events[:], proc(a, b: Event) -> bool {
		if a.pos != b.pos {
			return a.pos < b.pos
		}
		return a.local && !b.local
	})
	// Visible locals, outer scopes first; a scope ends before the scopes around it.
	stack := make([dynamic]int, context.temp_allocator) // indices into idx.names
	scope_end :: proc(idx: Nav_Index, l: int) -> u32 {
		s := idx.names[l].scope
		return max(u32) if s < 0 else idx.scopes[s][1]
	}
	for e in events {
		for len(stack) > 0 && scope_end(idx, stack[len(stack) - 1]) <= e.pos {
			pop(&stack)
		}
		j := same[e.k]
		if e.local {
			append(&stack, j)
			continue
		}
		if idx.names[j].member {
			continue
		}
		// The innermost scope that holds the use: scopes nest, so the deepest is the one
		// that starts last; among locals of one scope, the latest.
		best := -1
		best_scope := u32(0)
		for t := len(stack) - 1; t >= 0; t -= 1 {
			l := stack[t]
			s := idx.names[l].scope
			ss, se := u32(0), max(u32)
			if s >= 0 {
				ss, se = idx.scopes[s][0], idx.scopes[s][1]
			}
			if e.pos < ss || e.pos >= se {
				continue
			}
			if best < 0 || ss > best_scope {
				best, best_scope = l, ss
			}
		}
		out[e.k] = best
	}
	return out
}

// Whether locals `a` and `b` (same text) are one binding: the same local, or hoisted
// ones of one scope (TypeScript overloads: the signatures and the implementation).
@(private)
same_binding :: proc(idx: Nav_Index, a, b: int) -> bool {
	if a < 0 || b < 0 {
		return false
	}
	x, y := idx.names[a], idx.names[b]
	return a == b || (x.decl == .Local && y.decl == .Local && x.hoisted && y.hoisted && x.scope == y.scope && x.ns == y.ns)
}

// The local declaration that the use at `i` refers to, or -1.
nav_visible_local :: proc(idx: Nav_Index, text: []u8, i: int) -> int {
	same := same_names(idx, text, i)
	res := resolve_locals(idx, same)
	for j, k in same {
		if j == i {
			return res[k]
		}
	}
	return -1
}

Nav_Goto :: enum u8 {
	On_Declaration, // `i` is a declaration name
	Found, // one declaration: out[0]
	Choices, // several declarations with that name
	Out_Of_Scope, // only local declarations whose scope does not hold `i`
	Not_Found,
}

// Declarations for the name at `i`, in file order (see Nav_Goto). A plain use looks
// for a visible local, then file-level declarations; a member use (p.x, a::b) for
// fields, variants, and file-level declarations other than variables (methods, types,
// constants), never locals (but locals that are fields: this.r for `private r`).
nav_declarations :: proc(idx: Nav_Index, text: []u8, i: int, out: ^[dynamic]int) -> Nav_Goto {
	clear(out)
	n := idx.names[i]
	if n.decl != .None {
		append(out, i)
		return .On_Declaration
	}
	same := same_names(idx, text, i)
	if !n.member {
		res := resolve_locals(idx, same)
		for j, k in same {
			if j == i && res[k] >= 0 {
				for l in same {
					if same_binding(idx, l, res[k]) {
						append(out, l)
					}
				}
				return .Found if len(out) == 1 else .Choices
			}
		}
		implicit_targets(idx, same, n.start, out)
		switch len(out) {
		case 1:
			return .Found
		case 0:
		case:
			return .Choices
		}
	}
	for j in same {
		#partial switch idx.names[j].decl {
		case .Global:
			// p.x is a field or a method, never a file-level variable.
			if !n.member || idx.names[j].sym != .Variable {
				append(out, j)
			}
		case .Member:
			if n.member {
				append(out, j)
			}
		case .Local:
			if n.member && idx.names[j].field {
				append(out, j)
			}
		case .Definition:
			// NS.k reaches a @global k (a namespace's).
			if !n.member || idx.names[j].pinned {
				append(out, j)
			}
		}
	}
	switch len(out) {
	case 1:
		return .Found
	case 0:
	case:
		return .Choices
	}
	if n.member {
		return .Not_Found // p.x, a::b: a local named x is not it
	}
	for j in same {
		if idx.names[j].decl == .Local {
			append(out, j)
		}
	}
	return .Out_Of_Scope if len(out) > 0 else .Not_Found
}

// Uses of the name at `i`, in file order, declaration names left out. A local and its
// uses go together: when `i` is (or refers to) a local, only the uses that refer to it
// are listed. Otherwise the plain uses that no local shadows; member uses (p.x) when
// `i` is a field or a member use; and both for a file-level declaration with no field
// of that name (methods called as p.m(), items as a::m). A local that is a field
// (`private r`) lists its member uses (this.r) too, and a member use lists the plain
// uses of such locals. Returns the local the list is limited to, or -1.
nav_uses :: proc(idx: Nav_Index, text: []u8, i: int, out: ^[dynamic]int) -> (local: int) {
	clear(out)
	n := idx.names[i]
	same := same_names(idx, text, i)
	res := resolve_locals(idx, same)
	local = -1
	for j, k in same {
		if j == i {
			local = res[k]
		}
	}
	has_member, has_implicit := false, false
	for j in same {
		if idx.names[j].decl == .Member {
			has_member = true
			has_implicit |= idx.names[j].implicit
		}
		has_member |= idx.names[j].field
	}
	member_side := n.decl == .Member || (n.decl == .None && n.member)
	implicit := local < 0 && has_implicit && implicit_side(idx, same, i)
	plain := local >= 0 || !member_side
	members := local < 0 && (member_side || !has_member || implicit)
	for j, k in same {
		u := idx.names[j]
		if u.decl != .None {
			continue
		}
		switch {
		case u.member:
			if members || (local >= 0 && idx.names[local].field) {
				append(out, j)
			}
		case local >= 0:
			if same_binding(idx, res[k], local) {
				append(out, j)
			}
		case res[k] >= 0 && idx.names[res[k]].field:
			// A plain use of a field local (r in its constructor) goes with the member
			// uses of that field (this.r), not with a field declaration (r = 0).
			if n.decl == .None && n.member {
				append(out, j)
			}
		case res[k] < 0:
			// A plain use goes with the implicit member it reaches, else with the
			// file-level declarations.
			if (has_implicit && reaches_implicit(idx, same, u.start)) ? implicit : (plain && !implicit) {
				append(out, j)
			}
		}
	}
	return
}

// Implicit members (@member.implicit) in `same` that a plain use at `pos` reaches, in
// file order: those whose @scope (their type) holds `pos`; when none does and the file
// has no file-level declaration of that name, all of them (a use in an extension or in
// another file's type). Appended to `out`.
@(private)
implicit_targets :: proc(idx: Nav_Index, same: []int, pos: u32, out: ^[dynamic]int) {
	start := len(out)
	any, file_level := false, false
	for j in same {
		n := idx.names[j]
		#partial switch n.decl {
		case .Member:
			if !n.implicit {
				continue
			}
			any = true
			if n.scope < 0 || (idx.scopes[n.scope][0] <= pos && pos < idx.scopes[n.scope][1]) {
				append(out, j)
			}
		case .Global, .Definition:
			file_level = true
		}
	}
	if len(out) > start || !any || file_level {
		return
	}
	for j in same {
		if idx.names[j].decl == .Member && idx.names[j].implicit {
			append(out, j)
		}
	}
}

@(private)
reaches_implicit :: proc(idx: Nav_Index, same: []int, pos: u32) -> bool {
	tmp := make([dynamic]int, context.temp_allocator)
	implicit_targets(idx, same, pos, &tmp)
	return len(tmp) > 0
}

// Whether the name at `i` stands for an implicit member: it is one, it is a member use
// (self.x) in a file that has one of that name, or it is a plain use that reaches one.
@(private)
implicit_side :: proc(idx: Nav_Index, same: []int, i: int) -> bool {
	n := idx.names[i]
	has := false
	for j in same {
		has |= idx.names[j].decl == .Member && idx.names[j].implicit
	}
	switch {
	case !has:
		return false
	case n.decl == .Member:
		return n.implicit
	case n.decl != .None:
		return false
	case n.member:
		return true
	}
	return reaches_implicit(idx, same, n.start)
}

// Uses of `name` (namespace `ns`) in a file that may refer to a file-level declaration
// of that name in another file (gR), in file order. Declaration names are left out, and
// so are plain uses that a local of this file shadows. Member uses (p.x, a::b): when
// `member_side` (the name is a field or was a member use) only those; else those too,
// unless this file declares a field of that name (then p.x is that field). Same text is
// all that links the files: these are candidates, not resolved references.
nav_name_uses :: proc(idx: Nav_Index, text: []u8, name: string, ns: u8, member_side: bool, out: ^[dynamic]int) {
	clear(out)
	same := make([dynamic]int, context.temp_allocator)
	for n, j in idx.names {
		if n.ns == ns && int(n.end - n.start) == len(name) && string(text[n.start:n.end]) == name {
			append(&same, j)
		}
	}
	if len(same) == 0 {
		return
	}
	res := resolve_locals(idx, same[:])
	has_member := false
	for j in same {
		if idx.names[j].decl == .Member || idx.names[j].field {
			has_member = true
		}
	}
	for j, k in same {
		u := idx.names[j]
		if u.decl != .None {
			continue
		}
		if u.member ? (member_side || !has_member) : (!member_side && res[k] < 0) {
			append(out, j)
		}
	}
}

// Whether the name at `i` is a field or a member use (p.x, a::b): gR then lists member
// uses only. Not for an implicit member (a Swift or Kotlin property, or self.x for one):
// other files use those as plain names too (in extensions).
nav_member_side :: proc(idx: Nav_Index, text: []u8, i: int) -> bool {
	n := idx.names[i]
	if !(n.decl == .Member || (n.decl == .None && n.member)) {
		return false
	}
	return !implicit_side(idx, same_names(idx, text, i), i)
}
