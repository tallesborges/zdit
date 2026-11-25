package syntax

import "core:fmt"
import "core:strings"
import "core:testing"

// A fixture: `src` with marks. `‹name›` marks a name to query; the marks are removed
// before parsing and their offsets returned in order.
@(private = "file")
Fixture :: struct {
	text:  []u8,
	marks: [dynamic]int, // byte offsets of the marked names, in order
	idx:   Nav_Index,
	ctx:   Symbol_Context,
}

@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture, src: string, lang: Language) -> bool {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(src); {
		if strings.has_prefix(src[i:], "‹") {
			append(&f.marks, strings.builder_len(b))
			i += len("‹")
			continue
		}
		if strings.has_prefix(src[i:], "›") {
			i += len("›")
			continue
		}
		strings.write_byte(&b, src[i])
		i += 1
	}
	f.text = transmute([]u8)strings.to_string(b)
	ok: bool
	f.idx, ok = navigation(&f.ctx, f.text, lang, context.temp_allocator)
	testing.expect(t, ok, "navigation failed")
	return ok
}

@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	symbol_context_destroy(&f.ctx)
	delete(f.marks)
}

// "line:col name" for each name index.
@(private = "file")
where_ :: proc(f: ^Fixture, list: []int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for j, k in list {
		n := f.idx.names[j]
		line, col := 1, 1
		for p in 0 ..< int(n.start) {
			if f.text[p] == '\n' {
				line += 1
				col = 1
			} else {
				col += 1
			}
		}
		if k > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, "%d:%d %s", line, col, nav_text(f.idx, f.text, j))
	}
	return strings.to_string(b)
}

@(private = "file")
gd :: proc(f: ^Fixture, mark: int) -> (Nav_Goto, string) {
	out := make([dynamic]int, context.temp_allocator)
	i := nav_name_at(f.idx, f.text, f.marks[mark])
	if i < 0 {
		return .Not_Found, "no name"
	}
	r := nav_declarations(f.idx, f.text, i, &out)
	return r, where_(f, out[:])
}

@(private = "file")
gr :: proc(f: ^Fixture, mark: int) -> string {
	out := make([dynamic]int, context.temp_allocator)
	i := nav_name_at(f.idx, f.text, f.marks[mark])
	if i < 0 {
		return "no name"
	}
	nav_uses(f.idx, f.text, i, &out)
	return where_(f, out[:])
}

@(private = "file")
expect_gd :: proc(t: ^testing.T, f: ^Fixture, mark: int, want: Nav_Goto, at: string, loc := #caller_location) {
	got, where_at := gd(f, mark)
	testing.expectf(t, got == want && where_at == at, "gd at mark %d: got %v %q, want %v %q", mark, got, where_at, want, at, loc = loc)
}

@(test)
test_nav_rust :: proc(t: ^testing.T) {
	src := `struct Point { x: i32, y: i32 }
enum Shape { Circle(f64), Square }
fn area(s: Shape) -> f64 {
    match s { Shape::‹Circle›(r) => ‹r›, Shape::Square => 0.0 }
}
fn main() {
    let x = 1;
    let p = Point { x, y: 2 };
    {
        let x = "inner";
        println!("{}", ‹x›);
    }
    let total = ‹x› + p.‹x›; // x in a comment
    let s = "x in a string";
    ‹area›(Shape::Square);
    let ‹unused› = 0;
    ‹nothing›();
}
fn helper() { let r = 2; }
`
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, src, .Rust) {
		return
	}
	expect_gd(t, &f, 0, .Found, "2:14 Circle") // a variant, through a path
	expect_gd(t, &f, 1, .Found, "4:29 r") // the match binding, not helper's r
	expect_gd(t, &f, 2, .Found, "10:13 x") // the inner shadowing let
	expect_gd(t, &f, 3, .Found, "7:9 x") // the outer let, after the inner block
	expect_gd(t, &f, 4, .Found, "1:16 x") // p.x: the field, never a local
	expect_gd(t, &f, 5, .Found, "3:4 area")
	expect_gd(t, &f, 6, .On_Declaration, "16:9 unused")
	expect_gd(t, &f, 7, .Not_Found, "")

	// gr: the outer x and its uses only; comments and strings are skipped.
	testing.expect_value(t, gr(&f, 3), "8:21 x, 13:17 x")
	testing.expect_value(t, gr(&f, 2), "11:24 x")
	// The field: member uses (p.x) and the struct literal shorthand is a local use.
	testing.expect_value(t, gr(&f, 4), "13:23 x")
	testing.expect_value(t, gr(&f, 5), "15:5 area")
	testing.expect_value(t, gr(&f, 6), "")
}

@(test)
test_nav_go :: proc(t: ^testing.T) {
	src := `package p

type Point struct{ X, Y int }

func (p *Point) Move(dx int) { p.‹X› += ‹dx› }

func New() *Point { return &Point{‹X›: 1} }

func f(err error) error {
	if v, err := g(); err != nil {
		_ = v
		return ‹err›
	}
	q := ‹New›()
	q.‹Move›(2)
	return ‹err›
}

func g() (int, error) { var err error; return 0, err }
`
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, src, .Go) {
		return
	}
	expect_gd(t, &f, 0, .Found, "3:20 X")
	expect_gd(t, &f, 1, .Found, "5:22 dx")
	expect_gd(t, &f, 2, .Found, "3:20 X") // composite literal key: the field
	expect_gd(t, &f, 3, .Found, "10:8 err") // shadowed in the if
	expect_gd(t, &f, 4, .Found, "7:6 New")
	expect_gd(t, &f, 5, .Found, "5:17 Move") // method call: the method
	expect_gd(t, &f, 6, .Found, "9:8 err") // the parameter
	// gr on the parameter: not the if's err, not g's err.
	testing.expect_value(t, gr(&f, 6), "16:9 err")
	testing.expect_value(t, gr(&f, 3), "10:20 err, 12:10 err")
	testing.expect_value(t, gr(&f, 0), "5:34 X, 7:35 X")
}

@(test)
test_nav_odin :: proc(t: ^testing.T) {
	src := `package p

Color :: enum { Red, Blue }
Point :: struct { x, y: int }

add :: proc(a: int, b := 2) -> int {
	total := ‹a› + b
	p := Point{‹x› = 1}
	c := Color.‹Red›
	c = .‹Blue›
	for v, i in values { total += ‹i› }
	return total + p.‹x›
}

twice :: proc(x: int) -> int { return ‹add›(x, x) }
overload :: proc{add, twice}
use :: proc() { ‹overload›(1) ; ‹a›() }
`
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, src, .Odin) {
		return
	}
	expect_gd(t, &f, 0, .Found, "6:13 a")
	expect_gd(t, &f, 1, .Found, "4:19 x") // struct literal field
	expect_gd(t, &f, 2, .Found, "3:17 Red")
	expect_gd(t, &f, 3, .Found, "3:22 Blue") // implicit selector
	expect_gd(t, &f, 4, .Found, "11:9 i")
	expect_gd(t, &f, 5, .Found, "4:19 x")
	expect_gd(t, &f, 6, .Found, "6:1 add")
	expect_gd(t, &f, 7, .Found, "16:1 overload")
	// `a` outside add: not in scope, but offered.
	expect_gd(t, &f, 8, .Out_Of_Scope, "6:13 a")
	testing.expect_value(t, gr(&f, 6), "15:39 add, 16:18 add")
	testing.expect_value(t, gr(&f, 5), "8:13 x, 12:19 x")
}

@(test)
test_nav_bash :: proc(t: ^testing.T) {
	src := `#!/bin/bash
NAME="world"
greet() {
  local who="$1"
  echo "hello $‹who› ${‹NAME›}"
}
NAME=other
‹greet› "$NAME"   # greet in a comment
echo 'greet in a string'
for f in *.txt; do ‹greet› "$‹f›"; done
‹echo› done
`
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, src, .Bash) {
		return
	}
	expect_gd(t, &f, 0, .Found, "4:9 who")
	// Every assignment of a variable counts: two choices.
	expect_gd(t, &f, 1, .Choices, "2:1 NAME, 7:1 NAME")
	expect_gd(t, &f, 2, .Found, "3:1 greet")
	expect_gd(t, &f, 4, .Found, "10:5 f")
	expect_gd(t, &f, 5, .Not_Found, "") // a command, not declared here
	// Calls only: not the comment, not the string, not the variable namespace.
	testing.expect_value(t, gr(&f, 2), "8:1 greet, 10:20 greet")
	testing.expect_value(t, gr(&f, 1), "5:22 NAME, 8:9 NAME")
}

@(test)
test_nav_name_at :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, "fn main() {\n    ‹  ›let value = 1;\n‹›}\n", .Rust) {
		return
	}
	// On spaces before a name on the same line: that name (as Vim's gd).
	i := nav_name_at(f.idx, f.text, f.marks[0])
	testing.expect(t, i >= 0 && nav_text(f.idx, f.text, i) == "value")
	// End of a line with no name after it: none.
	testing.expect_value(t, nav_name_at(f.idx, f.text, f.marks[1]), -1)
	testing.expect(t, navigation_supported(.Go) && navigation_supported(.Bash))
	testing.expect(t, !navigation_supported(.Markdown) && !navigation_supported(.Json))
	_, ok := navigation(&f.ctx, f.text, .Markdown)
	testing.expect(t, !ok)
}

// Match arms, imports, macro arguments, and Odin named results.
@(test)
test_nav_edge_cases :: proc(t: ^testing.T) {
	{
		src := `use std::path::{Path, ‹PathBuf›};
const LIMIT: u8 = 3;
fn f(o: Option<u8>, path: &Path) -> u8 {
    match o { ‹None› => 0, Some(LIMIT) => 1, other => ‹other› }
}
fn g(p: &Path) { json!({"k": p.‹path›}); let n = ‹LIMIT›; }
`
		f: Fixture
		defer fixture_destroy(&f)
		if fixture(t, &f, src, .Rust) {
			expect_gd(t, &f, 0, .Not_Found, "") // an import, not f's parameter
			expect_gd(t, &f, 1, .Not_Found, "") // None is not a binding
			expect_gd(t, &f, 2, .Found, "4:44 other")
			expect_gd(t, &f, 3, .Not_Found, "") // p.path: a field, not f's parameter
			expect_gd(t, &f, 4, .Found, "2:7 LIMIT")
		}
	}
	{
		src := "package p\nf :: proc() -> (lo, hi: int, ok: bool) { ‹hi› = 1; return }\n"
		f: Fixture
		defer fixture_destroy(&f)
		if fixture(t, &f, src, .Odin) {
			expect_gd(t, &f, 0, .Found, "2:21 hi")
		}
	}
}

// Cases from review: shadowing on the right side, pattern constants, guards, Go range
// and select, map keys, local types, fields against package names, Odin positional
// struct literals, default values, enum values, and switch cases.
@(test)
test_nav_review_cases :: proc(t: ^testing.T) {
	{
		src := `const LIMIT: u8 = 3;
fn f(o: Option<u8>, ready: bool) -> u8 {
    let x = 1;
    let x = ‹x› + 1;
    match o { Some(‹LIMIT›) => x, Some(v) if ‹ready› => v, _ => 0 }
}
`
		f: Fixture
		defer fixture_destroy(&f)
		if fixture(t, &f, src, .Rust) {
			expect_gd(t, &f, 0, .Found, "3:9 x") // the right side sees the first x
			expect_gd(t, &f, 1, .Found, "1:7 LIMIT") // a constant in a pattern
			expect_gd(t, &f, 2, .Found, "2:21 ready") // a guard is a use
			testing.expect_value(t, gr(&f, 1), "5:20 LIMIT")
		}
	}
	{
		src := `package p

type T int
var X int
type S struct{ X int }

func f(xs []int, s S, ch chan int, k string) int {
	i := 0
	for i = range xs {}
	type T string
	select { case v := <-ch: _ = ‹v› }
	_ = map[string]int{‹k›: 1}
	return ‹i› + ‹X› + s.‹X›
}

func g() ‹T› { return 0 }
type Box[T any] struct{ V T }
var value ‹T›
`
		f: Fixture
		defer fixture_destroy(&f)
		if fixture(t, &f, src, .Go) {
			expect_gd(t, &f, 0, .Found, "11:16 v")
			expect_gd(t, &f, 1, .Found, "7:36 k") // a map key is a value
			expect_gd(t, &f, 2, .Found, "8:2 i")
			testing.expect_value(t, gr(&f, 2), "9:6 i, 13:9 i") // `for i = range` assigns i
			expect_gd(t, &f, 3, .Found, "4:5 X") // not the field
			expect_gd(t, &f, 4, .Found, "5:16 X") // the field
			testing.expect_value(t, gr(&f, 4), "13:19 X")
			testing.expect_value(t, gr(&f, 3), "13:13 X")
			expect_gd(t, &f, 5, .Found, "3:6 T") // not f's local T
			expect_gd(t, &f, 6, .Found, "3:6 T") // not Box's type parameter
		}
	}
	{
		src := `package p

LIMIT :: 3
E :: enum { A = LIMIT, B }
P :: struct { x, y: int }

f :: proc(x: int = LIMIT) -> P {
	y := 2
	switch x {
	case 1:
		y := 3
		_ = y
	case 2:
		_ = ‹y›
	}
	return P{‹x›, y}
}
`
		f: Fixture
		defer fixture_destroy(&f)
		if fixture(t, &f, src, .Odin) {
			expect_gd(t, &f, 0, .Found, "8:2 y") // case 1's y does not reach case 2
			expect_gd(t, &f, 1, .Found, "7:11 x") // a positional value, not the field
			// LIMIT: used as a default value and as an enum value, not declared there.
			out := make([dynamic]int, context.temp_allocator)
			i := nav_name_at(f.idx, f.text, strings.index(string(f.text), "LIMIT"))
			nav_uses(f.idx, f.text, i, &out)
			testing.expect_value(t, where_(&f, out[:]), "4:17 LIMIT, 7:20 LIMIT")
		}
	}
}

// gr on a name declared as a local in many functions: one pass, not one scan per use.
@(test)
test_nav_many_locals :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package p\n")
	for i in 0 ..< 20000 {
		fmt.sbprintf(&b, "func f%d(x int) int {{ return x }}\n", i)
	}
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, strings.to_string(b), .Go) {
		return
	}
	pos := strings.last_index(string(f.text), "return x") + len("return ")
	out := make([dynamic]int, context.temp_allocator)
	i := nav_name_at(f.idx, f.text, pos)
	local := nav_uses(f.idx, f.text, i, &out)
	testing.expect_value(t, len(out), 1)
	testing.expect(t, local >= 0)
	r := nav_declarations(f.idx, f.text, i, &out)
	testing.expect_value(t, r, Nav_Goto.Found)
}
