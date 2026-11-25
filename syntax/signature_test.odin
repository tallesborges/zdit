package syntax

import "core:fmt"
import "core:strings"
import "core:testing"

// "name signature" per function or method, for compact comparisons.
@(private = "file")
sigs :: proc(text: string, lang: Language) -> string {
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	list, ok := symbols(&ctx, transmute([]u8)text, lang, context.temp_allocator)
	if !ok {
		return "not ok"
	}
	b := strings.builder_make(context.temp_allocator)
	for s in list {
		if s.kind != .Function && s.kind != .Method {
			if s.sig_end > s.sig_start {
				fmt.sbprintf(&b, "unexpected signature on %s\n", text[s.name_start:s.name_end])
			}
			continue
		}
		fmt.sbprintf(&b, "%s %s\n", text[s.name_start:s.name_end], signature(transmute([]u8)text, s, lang, context.temp_allocator))
	}
	return strings.to_string(b)
}

@(test)
test_signatures_rust :: proc(t: ^testing.T) {
	src := `pub trait Shape {
    fn area(&self) -> f64;
}
impl<T: Clone> Wrapper<T> {
    pub async fn get<'a, K: Hash>(&'a self, key: &K) -> Option<&'a T> where K: Eq { None }
}
fn main() {}
fn split(
    input: &str, // the text
    /* nested /* block */ comment */ sep: char,
) -> Vec<(i32,)> {
    vec![]
}
fn quote(c: [u8; 2]) -> &'static str { "x" }
extern "C" { fn ext(len: usize) -> i32; }
struct S;
`
	testing.expect_value(t, sigs(src, .Rust), `area (&self) -> f64
get <'a, K: Hash>(&'a self, key: &K) -> Option<&'a T>
main ()
split (input: &str, sep: char) -> Vec<(i32,)>
quote (c: [u8; 2]) -> &'static str
ext (len: usize) -> i32
`)
}

@(test)
test_signatures_go :: proc(t: ^testing.T) {
	src := "package demo\n" + `
type Shape interface {
	Area() float64
	Scale(f float64) (Shape, error)
}
func New() *Point { return nil }
func (p *Point) Move(dx, dy int) {}
func Map[T, U any](xs []T, f func(T) U) []U { return nil }
func Long(
	a int,
	b string, /* why */
) (n int, err error) {
	return
}
func Tag(s string /* "x" */) string { return "` + "`/*`" + `" }
var Handler = func(x int) {}
`
	testing.expect_value(t, sigs(src, .Go), `Area () float64
Scale (f float64) (Shape, error)
New () *Point
Move (dx, dy int)
Map [T, U any](xs []T, f func(T) U) []U
Long (a int, b string) (n int, err error)
Tag (s string) string
`)
}

@(test)
test_signatures_odin :: proc(t: ^testing.T) {
	src := `package demo

Point :: struct { x, y: int }
add :: proc(a, b: int) -> int {
	inner :: proc() {}
	return a + b
}
add_many :: proc{add}
@(private)
hidden :: proc "c" () {}
join :: proc(
	parts: []string, // the parts
	sep := " // ",
	allocator := context.allocator,
) -> (res: string, err: Error) #optional_ok {
	return
}
divmod :: proc(x, y: $T) -> (T, T) where intrinsics.type_is_integer(T) { return x / y, x % y }
foreign lib {
	ext_fn :: proc(n: c.int) -> c.int ---
}
`
	testing.expect_value(t, sigs(src, .Odin), `add (a, b: int) -> int
inner ()
add_many 
hidden ()
join (parts: []string, sep := " // ", allocator := context.allocator) -> (res: string, err: Error)
divmod (x, y: $T) -> (T, T)
ext_fn (n: c.int) -> c.int
`)
}

// Bash functions declare no parameters: no signature, not an invented one.
@(test)
test_signatures_none :: proc(t: ^testing.T) {
	testing.expect_value(t, sigs("f() { echo $1; }\nfunction g { :; }\n", .Bash), "f \ng \n")
}

@(test)
test_signature_long :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "fn wide(")
	for i in 0 ..< 60 {
		fmt.sbprintf(&b, "a%d: u8, ", i)
	}
	strings.write_string(&b, ") {}\n")
	got := sigs(strings.to_string(b), .Rust)
	testing.expect(t, strings.has_prefix(got, "wide (a0: u8, a1: u8"))
	testing.expect(t, strings.has_suffix(got, "…\n"))
	testing.expect(t, len(got) <= len("wide ") + SIGNATURE_MAX_BYTES + len("…\n"))
}
