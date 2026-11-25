package syntax

import "core:fmt"
import "core:strings"
import "core:testing"

// "kind name parent" per symbol, for compact comparisons.
@(private = "file")
dump :: proc(text: string, lang: Language) -> string {
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	list, ok := symbols(&ctx, transmute([]u8)text, lang, context.temp_allocator)
	if !ok {
		return "not ok"
	}
	b := strings.builder_make(context.temp_allocator)
	for s in list {
		name := text[s.name_start:s.name_end]
		parent := text[list[s.parent].name_start:list[s.parent].name_end] if s.parent >= 0 else "-"
		scope := text[s.scope_start:s.scope_end]
		fmt.sbprintf(&b, "%v %s %s", s.kind, name, parent)
		if len(scope) > 0 {
			fmt.sbprintf(&b, " [%s]", scope)
		}
		if s.kind == .Heading {
			fmt.sbprintf(&b, " h%d", s.level)
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(test)
test_symbols_rust :: proc(t: ^testing.T) {
	src := `mod net {
    pub struct Conn { fd: i32 }
}
pub enum State { On, Off }
union U { a: u32 }
type Res<T> = Result<T, Err>;
pub trait Shape {
    type Item;
    const SIDES: u32;
    fn area(&self) -> f64;
}
impl<T: Clone> Shape for Wrapper<T> {
    fn area(&self) -> f64 { fn helper() {} const LOCAL: u8 = 1; static S: u8 = 2; 1.0 }
}
impl Conn {
    pub fn new() -> Self { Conn { fd: 0 } }
}
const LIMIT: u32 = 3;
static mut COUNT: u32 = 0;
macro_rules! square { ($x:expr) => { $x * $x }; }
// fn in_comment() {}
fn main() { let s = "fn in_string() {}"; }
`
	testing.expect_value(t, dump(src, .Rust), `Module net -
Struct Conn net
Enum State -
Union U -
Type Res -
Trait Shape -
Type Item Shape
Constant SIDES Shape
Function area Shape
Impl Wrapper<T> - [Shape]
Function area Wrapper<T>
Function helper area
Impl Conn -
Function new Conn
Constant LIMIT -
Variable COUNT -
Macro square -
Function main -
`)
}

@(test)
test_symbols_go :: proc(t: ^testing.T) {
	src := `package demo

const Max = 3
const (
	A = iota
	B
)
var Global, Other int
var (
	Cache int
)
type Point struct{ X, Y int }
type Shape interface {
	Area() float64
}
type ID = string
type Celsius float64
func New() *Point { var local int; var (grouped int); const inner = 1; return nil }
func (p *Point) Move(dx int) {}
func (p Pair[T]) First() T { return p.a }
`
	testing.expect_value(t, dump(src, .Go), `Constant Max -
Constant A -
Constant B -
Variable Global -
Variable Other -
Variable Cache -
Struct Point -
Interface Shape -
Method Area Shape
Type ID -
Type Celsius -
Function New -
Method Move - [Point]
Method First - [Pair]
`)
}

@(test)
test_symbols_odin :: proc(t: ^testing.T) {
	src := `package demo

import "core:fmt"

Point :: struct { x, y: int }
Color :: enum { Red, Blue }
Shape :: union { Point, Color }
MAX :: 10
Limit: int : 10
counter := 0
copy_of := counter
a, b := 1, 2
global_var: int = MAX
add :: proc(a, b: int) -> int {
	inner :: proc() {}
	local := 1
	LOCAL :: 2
	return a + b
}
add_many :: proc{add}
@(private) grouped :: proc{add, hidden}
@(private)
hidden :: proc "c" () {}
foreign lib {
	ext_fn :: proc() ---
}
Bits :: bit_field u8 { a: u8 | 4 }
`
	testing.expect_value(t, dump(src, .Odin), `Struct Point -
Enum Color -
Union Shape -
Constant MAX -
Constant Limit -
Variable counter -
Variable copy_of -
Variable a -
Variable b -
Variable global_var -
Function add -
Function inner add
Function add_many -
Function grouped -
Function hidden -
Function ext_fn -
Struct Bits -
`)
}

@(test)
test_symbols_markdown :: proc(t: ^testing.T) {
	src := "# Title *one*\n\nIntro.\n\n## Install\n\n### From source ###\n\nSetext Head\n-----------\n\nVersion #\n=========\n\n```rust\nfn not_a_symbol() {}\n```\n\n    # indented code, not a heading\n\n# Second\n## C#\n"
	testing.expect_value(t, dump(src, .Markdown), `Heading Title *one* - h1
Heading Install Title *one* h2
Heading From source Install h3
Heading Setext Head Title *one* h2
Heading Version # - h1
Heading Second - h1
Heading C# Second h2
`)
}

@(test)
test_symbols_edge_cases :: proc(t: ^testing.T) {
	testing.expect_value(t, dump("", .Rust), "")
	testing.expect_value(t, dump("plain text", .None), "not ok")
	// A syntax error keeps the declarations around it.
	got := dump("fn good() {}\nfn broken( {\nstruct After {}\n", .Rust)
	testing.expect(t, strings.has_prefix(got, "Function good -\n"), got)
	testing.expect(t, strings.contains(got, "Struct After"), got)
	testing.expect(t, symbols_supported(.Odin) && !symbols_supported(.None) && !symbols_supported(.Markdown_Inline))
}
