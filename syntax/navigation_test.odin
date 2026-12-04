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

@(private = "file")
SWIFT_NAV_SRC :: `import Foundation
let limit = 3
struct Point {
    var x: Double
    var label: String?
    init(x: Double, label: String? = nil) {
        self.‹x› = ‹x›
        self.label = label
    }
    func scaled(by factor: Double) -> Double {
        let x = ‹x› * factor
        if let label = ‹label› { print(‹label›) }
        guard let v = Optional(‹factor›) else { return 0 }
        for i in 0..<‹limit› { _ = ‹i› }
        // x in a comment, "x" in a string
        let s = "x \(‹x›)"
        return ‹x› + ‹v› + Double(s.count)
    }
    func area() -> Double { ‹x› * 2 }
}
enum Direction { case north, south }
extension Point {
    func flipped() -> Point { Point(‹x›: -‹x›, label: nil) }
}
func main() {
    let p = ‹Point›(x: 1)
    let d: Direction = .‹north›
    print(p.‹scaled›(by: 2), d)
    let q = { (n: Int) in ‹n› + ‹limit› }
    _ = q
}
`

// Swift: parameters, shadowing lets (the outer name on the right), if let / guard let,
// for and closure bindings, and properties reached as self.x, as plain x in methods,
// in an extension, and as argument labels. Comments and string text are skipped;
// interpolations are code.
@(test)
test_nav_swift :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, SWIFT_NAV_SRC, .Swift) {
		return
	}
	expect_gd(t, &f, 0, .Found, "4:9 x") // self.x: the property, not the parameter
	expect_gd(t, &f, 1, .Found, "6:10 x") // the parameter
	expect_gd(t, &f, 2, .Found, "4:9 x") // let x = x: the property on the right
	expect_gd(t, &f, 3, .Found, "5:9 label") // if let label = label: the property
	expect_gd(t, &f, 4, .Found, "12:16 label") // inside the if: the binding
	expect_gd(t, &f, 5, .Found, "10:20 factor") // not the `by` label
	expect_gd(t, &f, 6, .Found, "2:5 limit")
	expect_gd(t, &f, 7, .Found, "14:13 i")
	expect_gd(t, &f, 8, .Found, "11:13 x") // in an interpolation: the local
	expect_gd(t, &f, 9, .Found, "11:13 x")
	expect_gd(t, &f, 10, .Found, "13:19 v") // guard let: visible after the guard
	expect_gd(t, &f, 11, .Found, "4:9 x") // x in another method: the property
	expect_gd(t, &f, 12, .Found, "4:9 x") // an argument label
	expect_gd(t, &f, 13, .Found, "4:9 x") // in an extension
	expect_gd(t, &f, 14, .Found, "3:8 Point")
	expect_gd(t, &f, 15, .Found, "21:23 north") // .north: the case
	expect_gd(t, &f, 16, .Found, "10:10 scaled")
	expect_gd(t, &f, 17, .Found, "29:16 n")
	expect_gd(t, &f, 18, .Found, "2:5 limit")

	// The property: self.x, labels, and the plain uses no local or parameter shadows.
	prop := "7:14 x, 11:17 x, 19:29 x, 23:37 x, 23:41 x, 26:19 x"
	testing.expect_value(t, gr(&f, 0), prop)
	testing.expect_value(t, gr(&f, 11), prop)
	testing.expect_value(t, gr(&f, 1), "7:18 x") // the parameter
	testing.expect_value(t, gr(&f, 8), "16:22 x, 17:16 x") // the local
	testing.expect_value(t, gr(&f, 3), "8:14 label, 12:24 label, 23:44 label")
	testing.expect_value(t, gr(&f, 4), "12:38 label")
	testing.expect_value(t, gr(&f, 10), "17:20 v")
	testing.expect_value(t, gr(&f, 14), "22:11 Point, 23:23 Point, 23:31 Point, 26:13 Point")
}

@(private = "file")
KOTLIN_NAV_SRC :: `package com.example.geo

import kotlin.math.sqrt

val limit = 3

class Point(val x: Double, label: String?) {
    var name: String = ‹label› ?: "none"

    fun scaled(factor: Double): Double {
        val x = ‹x› * factor
        for (i in 0 until ‹limit›) { println(‹i›) }
        // x in a comment, "x" in a string
        val s = "x $‹x› ${‹name›.length}"
        val f = { n: Int -> ‹n› + ‹limit› }
        return ‹x› + this.‹x› + s.length + f(1)
    }

    fun area(): Double = ‹x› * 2

    companion object {
        const val K = 1
    }
}

enum class Direction { NORTH, SOUTH }

fun main() {
    val p = ‹Point›(x = 1.0, label = null)
    val d = Direction.‹NORTH›
    println(p.‹scaled›(2.0) + ‹sqrt›(Point.‹K›.toDouble()))
    try { println(d) } catch (e: Exception) { println(‹e›) }
    when (val r = p.area()) { else -> println(‹r›) }
}
`

// Kotlin: the same cases, with primary constructor parameters, $name and ${ } string
// templates, named arguments, companion and enum members, catch and when bindings.
@(test)
test_nav_kotlin :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, KOTLIN_NAV_SRC, .Kotlin) {
		return
	}
	expect_gd(t, &f, 0, .Found, "7:28 label") // a constructor parameter
	expect_gd(t, &f, 1, .Found, "7:17 x") // val x = x: the property on the right
	expect_gd(t, &f, 2, .Found, "5:5 limit")
	expect_gd(t, &f, 3, .Found, "12:14 i")
	expect_gd(t, &f, 4, .Found, "11:13 x") // $x: the local
	expect_gd(t, &f, 5, .Found, "8:9 name") // ${name.length}
	expect_gd(t, &f, 6, .Found, "15:19 n")
	expect_gd(t, &f, 7, .Found, "5:5 limit")
	expect_gd(t, &f, 8, .Found, "11:13 x")
	expect_gd(t, &f, 9, .Found, "7:17 x") // this.x: the property
	expect_gd(t, &f, 10, .Found, "7:17 x") // x in another method
	expect_gd(t, &f, 11, .Found, "7:7 Point")
	expect_gd(t, &f, 12, .Found, "26:24 NORTH")
	expect_gd(t, &f, 13, .Found, "10:9 scaled")
	expect_gd(t, &f, 14, .Not_Found, "") // imported: no declaration in this file
	expect_gd(t, &f, 15, .Found, "22:19 K") // a companion object constant
	expect_gd(t, &f, 16, .Found, "32:31 e")
	expect_gd(t, &f, 17, .Found, "33:15 r")

	prop := "11:17 x, 16:25 x, 19:26 x, 29:19 x" // and the named argument x = 1.0
	testing.expect_value(t, gr(&f, 1), prop)
	testing.expect_value(t, gr(&f, 9), prop)
	testing.expect_value(t, gr(&f, 8), "14:21 x, 16:16 x")
	testing.expect_value(t, gr(&f, 0), "8:24 label, 29:28 label")
	testing.expect_value(t, gr(&f, 12), "30:23 NORTH")
}

// Same-name methods in two types: p.area() offers both (no type checking); a local
// shadows a property in its scope only.
@(test)
test_nav_swift_kotlin_ambiguous :: proc(t: ^testing.T) {
	{
		src := `struct Square { var side = 1.0; func area() -> Double { side * side } }
struct Circle {
    var side = 2.0
    func area() -> Double { 3 * side }
    func shrink() { let side = 0.5; print(‹side›) }
    func grow() { print(‹side›) }
}
func total(s: Square) -> Double { s.‹area›() }
`
		f: Fixture
		defer fixture_destroy(&f)
		if fixture(t, &f, src, .Swift) {
			expect_gd(t, &f, 0, .Found, "5:25 side") // the local
			expect_gd(t, &f, 1, .Found, "3:9 side") // Circle's property: the type holds the use
			expect_gd(t, &f, 2, .Choices, "1:38 area, 4:10 area")
		}
	}
	{
		src := `class Square(val side: Double) { fun area() = side * side }
class Circle(val side: Double) {
    fun area() = 3 * side
    fun shrink() { val side = 0.5; println(‹side›) }
    fun grow() { println(‹side›) }
}
fun total(s: Square) = s.‹area›()
`
		f: Fixture
		defer fixture_destroy(&f)
		if fixture(t, &f, src, .Kotlin) {
			expect_gd(t, &f, 0, .Found, "4:24 side")
			expect_gd(t, &f, 1, .Found, "2:18 side")
			expect_gd(t, &f, 2, .Choices, "1:38 area, 3:9 area")
		}
	}
}

@(private = "file")
TS_NAV_SRC :: `import { readFile } from "fs";
import * as path from "path";
import Default, { join as joinPath } from "./util";

export const LIMIT = 3;

interface Point {
  label: string;
  area(): number;
}

enum Mode { On, Off = 2 }

export class Shape implements ‹Point› {
  label = "x";
  #cache = 0;
  constructor(private readonly r: number, public name?: string) {
    console.log(‹r›, ‹name›);
  }
  area(): number {
    const r = this.‹r› * ‹LIMIT›;
    return r * this.#‹cache› + ‹r›;
  }
}

function describe<T extends Point>(p: T, ...rest: number[]): string {
  const { label, area: size } = p;
  for (const n of ‹rest›) { console.log(‹n›); }
  try { ‹readFile›("x"); } catch (err) { console.log(‹err›); }
  // label in a comment, "label" in a string
  const show = (x: number) => ` + "`${‹label›}: ${‹x›}`" + `;
  const o = { label: ‹size›, mode: Mode.‹Off› };
  return show(p.‹label›.length) + ‹joinPath›(‹Default›, ‹path›.sep) + o.label;
}

const shape = new ‹Shape›(1, "a");
shape.‹area›();
let t: ‹T›;
`

// TypeScript: imports (a renamed, default, or namespace import declares a name; a plain
// named import does not), parameter properties (this.r and plain r in the
// constructor), shadowing, destructuring, rest, for-of and catch bindings, template
// substitutions, enum members, and #private fields.
@(test)
test_nav_typescript :: proc(t: ^testing.T) {
	testing.expect(t, navigation_supported(.Typescript) && navigation_supported(.Tsx))
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, TS_NAV_SRC, .Typescript) {
		return
	}
	expect_gd(t, &f, 0, .Found, "7:11 Point")
	expect_gd(t, &f, 1, .Found, "17:32 r") // the parameter property, in the constructor
	expect_gd(t, &f, 2, .Found, "17:50 name")
	expect_gd(t, &f, 3, .Found, "17:32 r") // this.r: the field
	expect_gd(t, &f, 4, .Found, "5:14 LIMIT")
	expect_gd(t, &f, 5, .Found, "16:3 #cache")
	expect_gd(t, &f, 6, .Found, "21:11 r") // the local shadows the field
	expect_gd(t, &f, 7, .Found, "26:45 rest")
	expect_gd(t, &f, 8, .Found, "28:14 n")
	expect_gd(t, &f, 9, .Not_Found, "") // a named import: declared in another file
	expect_gd(t, &f, 10, .Found, "29:33 err")
	expect_gd(t, &f, 11, .Found, "27:11 label") // ${label}: the destructured local
	expect_gd(t, &f, 12, .Found, "31:17 x")
	expect_gd(t, &f, 13, .Found, "27:24 size")
	expect_gd(t, &f, 14, .Found, "12:17 Off")
	expect_gd(t, &f, 15, .Choices, "8:3 label, 15:3 label") // p.label: no types, every member
	expect_gd(t, &f, 16, .Found, "3:27 joinPath")
	expect_gd(t, &f, 17, .Found, "3:8 Default")
	expect_gd(t, &f, 18, .Found, "2:13 path")
	expect_gd(t, &f, 19, .Found, "14:14 Shape")
	expect_gd(t, &f, 20, .Choices, "9:3 area, 20:3 area") // no types: both methods
	expect_gd(t, &f, 21, .Out_Of_Scope, "26:19 T") // T is local to describe

	testing.expect_value(t, gr(&f, 1), "18:17 r, 21:20 r") // the parameter property
	testing.expect_value(t, gr(&f, 6), "22:12 r, 22:30 r") // the local
	testing.expect_value(t, gr(&f, 15), "32:15 label, 33:17 label, 33:65 label") // members, keys too
	testing.expect_value(t, gr(&f, 11), "31:34 label")
	testing.expect_value(t, gr(&f, 0), "14:31 Point, 26:29 Point")
}

// TSX: the same query on the TSX grammar. A component tag is a use of its function, a
// destructured prop is a parameter, and attribute names are member uses.
@(test)
test_nav_tsx :: proc(t: ^testing.T) {
	src := `type Props = { title: string };

function Panel({ title }: Props) {
  const [open, setOpen] = useState(false);
  return <div onClick={() => ‹setOpen›(!‹open›)}>{‹title›}</div>;
}

export const App = () => <‹Panel› ‹title›="a" />;
`
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, src, .Tsx) {
		return
	}
	expect_gd(t, &f, 0, .Found, "4:16 setOpen")
	expect_gd(t, &f, 1, .Found, "4:10 open")
	expect_gd(t, &f, 2, .Found, "3:18 title")
	expect_gd(t, &f, 3, .Found, "3:10 Panel")
	expect_gd(t, &f, 4, .Found, "1:16 title") // an attribute: the prop's property
	testing.expect_value(t, gr(&f, 3), "8:27 Panel")
}

@(private = "file")
TS_SCOPES_SRC :: `import { area } from "./point";
const key = 1;
let cb: (key: number) => void;
console.log(‹key›);
function make(r: number) {
  return class extends Base {
    constructor(private r: number, protected override readonly id?: string) { console.log(‹r›); }
    get value() { return this.‹r› + ‹r› + this.‹id›!.length; }
  };
}
function a() { ‹helper›(); function helper() {} }
function b() { function helper() {} ‹helper›(); }
type First<T> = T extends [infer U extends ‹Base›] ? ‹U› : never;
class Base {}
‹area›(1);
export declare const VERSION: string;
‹VERSION›;
class C {}
function f() { class C {} return new ‹C›(); }
function g(k: number) {
  function ov(a: string): void;
  function ov(a: any) {}
  switch (k) { case 1: ‹sw›(); function sw() {} }
}
‹ov›(1);
`

// TypeScript scopes: function type parameters stay in the type; a parameter property is
// a local in its constructor and a field for this.r, not a plain r elsewhere; a function
// declared in a block belongs to that block, from its start; `infer U extends B` declares
// U only; a plain named import is a use; `export declare const` is declared; classes
// and overloads in a function, and functions in a switch clause, are local.
@(test)
test_nav_typescript_scopes :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, TS_SCOPES_SRC, .Typescript) {
		return
	}
	expect_gd(t, &f, 0, .Found, "2:7 key") // not the callback type's parameter
	expect_gd(t, &f, 1, .Found, "7:25 r") // the parameter property, in the constructor
	expect_gd(t, &f, 2, .Found, "7:25 r") // this.r: the field
	expect_gd(t, &f, 3, .Found, "5:15 r") // a plain r in a method: make's parameter
	expect_gd(t, &f, 4, .Found, "7:64 id") // this.id: an optional override field
	expect_gd(t, &f, 5, .Found, "11:35 helper") // used before its declaration in a
	expect_gd(t, &f, 6, .Found, "12:25 helper") // b's own
	expect_gd(t, &f, 7, .Found, "14:7 Base")
	expect_gd(t, &f, 8, .Found, "13:34 U")
	expect_gd(t, &f, 9, .Not_Found, "") // imported: declared in another file
	expect_gd(t, &f, 10, .Found, "16:22 VERSION")
	expect_gd(t, &f, 11, .Found, "19:22 C") // the class in f, not the file's
	expect_gd(t, &f, 12, .Found, "23:39 sw") // a function in a switch clause
	expect_gd(t, &f, 13, .Out_Of_Scope, "21:12 ov, 22:12 ov") // g's overloads only

	testing.expect_value(t, gr(&f, 9), "1:10 area, 15:1 area") // the import and the call
	testing.expect_value(t, gr(&f, 1), "7:91 r, 8:31 r") // the constructor's r and this.r
	testing.expect_value(t, gr(&f, 2), "7:91 r, 8:31 r") // the same from this.r
	testing.expect_value(t, gr(&f, 5), "11:16 helper")
}

// TypeScript: a field declaration's uses leave out plain uses of another class's
// parameter property; declarations in `declare global` and a namespace's exported
// variables stay file-level;
// nested overloads and their implementation are one binding.
@(test)
test_nav_typescript_bindings :: proc(t: ^testing.T) {
	src := `class A { ‹r› = 0; m() { return this.r; } }
class B { constructor(private r: number) { console.log(r); } }
export {};
declare global { interface ‹Entity› {} }
let x: ‹Entity›;
namespace NS { export const k = 1; interface X {} }
const y = NS.‹k›;
function g() {
  function ‹f›(x: string): void;
  function ‹f›(x: any) {}
  ‹f›("x");
}
const kk = 1;
namespace N { const kk = 2; export const v = ‹kk›; }
console.log(‹kk›);
declare namespace API { export namespace V1 { interface Item {} } namespace V2 { interface I2 { n: number } } }
let z: API.V1.‹Item› | API.V2.‹I2›;
declare global { export var appVersion: string; }
console.log(‹appVersion›);
`
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f, src, .Typescript) {
		return
	}
	testing.expect_value(t, gr(&f, 0), "1:36 r") // not console.log(r) in B
	expect_gd(t, &f, 2, .Found, "4:28 Entity")
	expect_gd(t, &f, 3, .Found, "6:29 k")
	expect_gd(t, &f, 6, .Choices, "9:12 f, 10:12 f")
	testing.expect_value(t, gr(&f, 1), "5:8 Entity")
	testing.expect_value(t, gr(&f, 4), "11:3 f")
	testing.expect_value(t, gr(&f, 5), "11:3 f")
	// A namespace's own (not exported) declaration stays local to it.
	expect_gd(t, &f, 7, .Found, "14:21 kk")
	expect_gd(t, &f, 8, .Found, "13:7 kk")
	// In an ambient namespace, also a nested one, every declaration is visible outside.
	expect_gd(t, &f, 9, .Found, "16:57 Item")
	expect_gd(t, &f, 10, .Found, "16:92 I2")
	expect_gd(t, &f, 11, .Found, "18:29 appVersion") // exported in `declare global`
}
