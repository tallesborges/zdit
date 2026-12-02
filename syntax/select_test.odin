package syntax

import "core:strings"
import "core:testing"

// `src` with one `‸` (the cursor, removed before parsing): the text and its offset.
@(private = "file")
cursor_text :: proc(src: string) -> (text: []u8, at: int) {
	at = strings.index(src, "‸")
	s, _ := strings.replace(src, "‸", "", 1, context.temp_allocator)
	return transmute([]u8)s, at
}

// What vif (`inner`) or vaf selects with the cursor at ‸, pressed `times` times (each
// from the selection before).
@(private = "file")
pick_function :: proc(src: string, lang: Language, inner: bool, times := 1, obj := Text_Object.Function) -> (string, Object_Result) {
	text, at := cursor_text(src)
	tree := select_parse(text, lang)
	defer if tree != nil {
		ts_tree_delete(tree)
	}
	lo, hi := at, at + 1
	r: Syntax_Range
	res := Object_Result.None
	for _ in 0 ..< times {
		r, res = object_range(tree, lang, text, lo, hi, obj, inner)
		if res != .Found {
			return "", res
		}
		lo, hi = r.start, r.end
	}
	return strings.clone(string(text[r.start:r.end]), context.temp_allocator), res
}

@(private = "file")
expect_pick :: proc(t: ^testing.T, src: string, lang: Language, inner: bool, want: string, times := 1, obj := Text_Object.Function, loc := #caller_location) {
	got, res := pick_function(src, lang, inner, times, obj)
	testing.expectf(t, res == .Found && got == want, "%v %v %s x%d: got %v %q, want %q", lang, obj, "inner" if inner else "outer", times, res, got, want, loc = loc)
}

// Each language's functions: the body's inside (vif) and the whole definition (vaf),
// with the cursor in the body.
@(test)
test_function_range_languages :: proc(t: ^testing.T) {
	expect_pick(t, "fn add(a: i32) -> i32 {\n    let s = a‸ + 1;\n    s\n}\n", .Rust, true, "let s = a + 1;\n    s")
	expect_pick(t, "fn add(a: i32) -> i32 {\n    let s = a‸ + 1;\n    s\n}\n", .Rust, false, "fn add(a: i32) -> i32 {\n    let s = a + 1;\n    s\n}")
	expect_pick(t, "impl A {\n    pub fn get(&self) -> u8 { self.‸v }\n}\n", .Rust, false, "pub fn get(&self) -> u8 { self.v }")
	expect_pick(t, "func (s *S) Run() error {\n\treturn s.‸err\n}\n", .Go, true, "return s.err")
	expect_pick(t, "func (s *S) Run() error {\n\treturn s.‸err\n}\n", .Go, false, "func (s *S) Run() error {\n\treturn s.err\n}")
	expect_pick(t, "package x\n\nrun :: proc(a: int) -> int {\n\treturn a‸ * 2\n}\n", .Odin, true, "return a * 2")
	expect_pick(t, "package x\n\nrun :: proc(a: int) -> int {\n\treturn a‸ * 2\n}\n", .Odin, false, "run :: proc(a: int) -> int {\n\treturn a * 2\n}")
	expect_pick(t, "greet() {\n  echo \"hi‸\"\n}\n", .Bash, true, "echo \"hi\"")
	expect_pick(t, "class A:\n    def f(self):\n        x = 1\n        return ‸x\n", .Python, true, "x = 1\n        return x")
	expect_pick(t, "class A:\n    def f(self):\n        x = 1\n        return ‸x\n", .Python, false, "def f(self):\n        x = 1\n        return x")
	expect_pick(t, "@cache\ndef f():\n    return ‸1\n", .Python, false, "@cache\ndef f():\n    return 1")
	expect_pick(t, "export function f(a) {\n  return a‸;\n}\n", .Javascript, false, "export function f(a) {\n  return a;\n}")
	expect_pick(t, "class A {\n  m(): number {\n    return 1‸;\n  }\n}\n", .Typescript, true, "return 1;")
	expect_pick(t, "const C = () => <div>{x‸}</div>;\n", .Tsx, true, "<div>{x}</div>")
	expect_pick(t, "template <typename T>\nT id(T v) {\n  return v‸;\n}\n", .Cpp, false, "template <typename T>\nT id(T v) {\n  return v;\n}")
	expect_pick(t, "@implementation A\n- (int)f {\n    return 1‸;\n}\n@end\n", .Objc, true, "return 1;")
	expect_pick(t, "struct A {\n    func f() -> Int {\n        return 1‸\n    }\n}\n", .Swift, true, "return 1")
	expect_pick(t, "struct A {\n    init(a: Int) {\n        self.a = a‸\n    }\n}\n", .Swift, false, "init(a: Int) {\n        self.a = a\n    }")
	expect_pick(t, "class A {\n    fun f(): Int {\n        return 1‸\n    }\n}\n", .Kotlin, true, "return 1")
	expect_pick(t, "fun h() = 1‸ + 2\n", .Kotlin, true, "1 + 2")
	expect_pick(t, "class A {\n    constructor(a: Int) { x(‸) }\n}\n", .Kotlin, true, "x()")
	expect_pick(t, "class A {\n  A() {\n    super();‸\n  }\n  int f() { return 1; }\n}\n", .Java, true, "super();")
}

// Nested functions: the innermost first; the same keys again select the next one out.
// The cursor on a function's name or signature selects that function's body.
@(test)
test_function_range_nesting :: proc(t: ^testing.T) {
	src := "fn outer() {\n    let f = |x| {\n        x‸ + 1\n    };\n    f(2);\n}\n"
	expect_pick(t, src, .Rust, true, "x + 1")
	expect_pick(t, src, .Rust, false, "|x| {\n        x + 1\n    }")
	expect_pick(t, src, .Rust, true, "let f = |x| {\n        x + 1\n    };\n    f(2);", times = 2)
	expect_pick(t, src, .Rust, false, "fn outer() {\n    let f = |x| {\n        x + 1\n    };\n    f(2);\n}", times = 2)
	_, res := pick_function(src, .Rust, false, times = 3)
	testing.expect_value(t, res, Object_Result.None) // no function out of outer
	expect_pick(t, "func ‸run() {\n\tgo func() {\n\t\twork()\n\t}()\n}\n", .Go, true, "go func() {\n\t\twork()\n\t}()")
	expect_pick(t, "package x\n\nrun :: proc() {\n\tf := proc() {\n\t\twork(‸)\n\t}\n}\n", .Odin, false, "proc() {\n\t\twork()\n\t}")
	expect_pick(t, "def f():\n    g = lambda x: x‸ + 1\n    return g\n", .Python, true, "x + 1")
	expect_pick(t, "items.map(x => x‸ * 2);\n", .Javascript, false, "x => x * 2")
}

// Edges: the end of the file without a line break, Unicode, an empty body, no function,
// a language without rules, and a parse with an error.
@(test)
test_function_range_edges :: proc(t: ^testing.T) {
	expect_pick(t, "fn f() {\n    g(‸)\n}", .Rust, true, "g()")
	expect_pick(t, "fn f() {\n    g(‸)\n}", .Rust, false, "fn f() {\n    g()\n}")
	expect_pick(t, "fn ñame() -> &str {\n    \"çà‸ va 🙂\"\n}\n", .Rust, true, "\"çà va 🙂\"")
	_, res := pick_function("fn f() {‸}\n", .Rust, true)
	testing.expect_value(t, res, Object_Result.Empty_Body)
	_, res = pick_function("fn f() {‸}\n", .Rust, false)
	testing.expect_value(t, res, Object_Result.Found)
	_, res = pick_function("const A: u8 = ‸1;\n", .Rust, true)
	testing.expect_value(t, res, Object_Result.None)
	_, res = pick_function("{\"a\": ‸1}\n", .Json, true)
	testing.expect_value(t, res, Object_Result.Unsupported)
	testing.expect(t, !object_supported(.Markdown, .Function))
	testing.expect(t, object_supported(.Kotlin, .Function))
	with: [dynamic]Language
	defer delete(with)
	for lang in Language {
		if object_supported(lang, .Function) {
			append(&with, lang)
		}
	}
	testing.expect_value(t, len(with), 14) // Odin Rust Go Bash Python JS TS TSX C++ ObjC Swift Kotlin Java Make
	// A syntax error in another function does not hide this one.
	expect_pick(t, "fn broken( {\n\nfn ok() {\n    1‸\n}\n", .Rust, false, "fn ok() {\n    1\n}")
}

// Classes (vic / vac): each language's class-like declarations, with the cursor inside a
// method too; nested classes, and the same keys again for the next one out.
@(test)
test_class_range_languages :: proc(t: ^testing.T) {
	C :: Text_Object.Class
	expect_pick(t, "struct P {\n    x: u8,‸\n}\n", .Rust, true, "x: u8,", obj = C)
	expect_pick(t, "struct P {\n    x: u8,‸\n}\n", .Rust, false, "struct P {\n    x: u8,\n}", obj = C)
	expect_pick(t, "struct T(u8, ‸u16);\n", .Rust, true, "u8, u16", obj = C)
	expect_pick(t, "impl P {\n    fn f(&self) { g(‸) }\n}\n", .Rust, true, "fn f(&self) { g() }", obj = C)
	expect_pick(t, "mod m {\n    enum E { A‸, B }\n}\n", .Rust, false, "enum E { A, B }", obj = C)
	expect_pick(t, "mod m {\n    enum E { A‸, B }\n}\n", .Rust, false, "mod m {\n    enum E { A, B }\n}", times = 2, obj = C)
	expect_pick(t, "type P struct {\n\tX int‸\n}\n", .Go, true, "X int", obj = C)
	expect_pick(t, "type R interface {\n\tRead() error‸\n}\n", .Go, true, "Read() error", obj = C)
	expect_pick(t, "type ID in‸t\n", .Go, false, "type ID int", obj = C)
	_, res := pick_function("type ID in‸t\n", .Go, true, obj = C)
	testing.expect_value(t, res, Object_Result.None) // no body
	expect_pick(t, "package x\n\nP :: struct {\n\tx: int‸,\n}\n", .Odin, true, "x: int,", obj = C)
	expect_pick(t, "@dataclass\nclass A:\n    x: int‸ = 1\n", .Python, false, "@dataclass\nclass A:\n    x: int = 1", obj = C)
	expect_pick(t, "class A:\n    class B:\n        y‸ = 2\n", .Python, true, "y = 2", obj = C)
	expect_pick(t, "class A:\n    class B:\n        y‸ = 2\n", .Python, true, "class B:\n        y = 2", times = 2, obj = C)
	expect_pick(t, "export class A {\n  m() { return 1‸; }\n}\n", .Javascript, false, "export class A {\n  m() { return 1; }\n}", obj = C)
	expect_pick(t, "interface I {\n  a: number‸;\n}\n", .Typescript, true, "a: number;", obj = C)
	expect_pick(t, "type O = { a: n‸umber };\n", .Typescript, true, "a: number", obj = C)
	expect_pick(t, "const C = class { m() { x‸ } };\n", .Tsx, true, "m() { x }", obj = C)
	expect_pick(t, "template <class T>\nstruct S {\n  T v‸;\n};\n", .Cpp, false, "template <class T>\nstruct S {\n  T v;\n};", obj = C)
	expect_pick(t, "@implementation A\n- (void)f { g(‸); }\n@end\n", .Objc, true, "- (void)f { g(); }", obj = C)
	expect_pick(t, "extension A {\n    func f() { g(‸) }\n}\n", .Swift, true, "func f() { g() }", obj = C)
	expect_pick(t, "enum class E { A‸, B }\n", .Kotlin, true, "A, B", obj = C)
	expect_pick(t, "object O {\n    val x = 1‸\n}\n", .Kotlin, true, "val x = 1", obj = C)
	expect_pick(t, "record R(int a) {\n  void f() { g(‸); }\n}\n", .Java, true, "void f() { g(); }", obj = C)
	expect_pick(t, "# A\n\ntext‸\n\n## B\n\nmore\n", .Markdown, true, "text\n\n## B\n\nmore", obj = C)
	expect_pick(t, "# A\n\ntext\n\n## B\n\nmo‸re\n", .Markdown, false, "## B\n\nmore", obj = C)
	_, res = pick_function("f() { ‸x; }\n", .Bash, true, obj = C)
	testing.expect_value(t, res, Object_Result.Unsupported)
	testing.expect(t, object_supported(.Markdown, .Class) && !object_supported(.Bash, .Class))
}

// Arguments (via / vaa) in any grammar: the item under the cursor; around takes the comma
// and the blanks after it, or before it for the last item. Nested lists: the innermost,
// then the next one out. Not in a list: nothing.
@(test)
test_argument_range :: proc(t: ^testing.T) {
	A :: Text_Object.Argument
	expect_pick(t, "fn f() { g(a, b‸b, c); }\n", .Rust, true, "bb", obj = A)
	expect_pick(t, "fn f() { g(a, b‸b, c); }\n", .Rust, false, "bb, ", obj = A)
	expect_pick(t, "fn f() { g(a, bb, ‸c); }\n", .Rust, false, ", c", obj = A) // the last item
	expect_pick(t, "fn f() { g(a‸, bb, c); }\n", .Rust, false, "a, ", obj = A)
	expect_pick(t, "fn f() { g(on‸ly); }\n", .Rust, false, "only", obj = A)
	expect_pick(t, "fn f() { g(a‸, b); }\n", .Rust, true, "a", obj = A) // on a comma: the item before
	expect_pick(t, "fn f() { g(a, ‸ b); }\n", .Rust, true, "b", obj = A) // blanks: the next
	expect_pick(t, "fn f(x: u8, y: Vec<‸u8>) {}\n", .Rust, true, "u8", obj = A)
	expect_pick(t, "fn f(x: u8, y: Vec<‸u8>) {}\n", .Rust, true, "y: Vec<u8>", times = 2, obj = A)
	expect_pick(t, "fn f() { g(a, h(x‸, y), c); }\n", .Rust, true, "x", obj = A)
	expect_pick(t, "fn f() { g(a, h(x‸, y), c); }\n", .Rust, false, "h(x, y), ", times = 2, obj = A)
	expect_pick(t, "fn f() { let c = |a, ‸b| a; }\n", .Rust, true, "b", obj = A)
	expect_pick(t, "fn f() { S { a: 1, b‸: 2 }; }\n", .Rust, false, ", b: 2", obj = A)
	// Multi-line, with a trailing comma: the last item takes its own comma.
	src := "call(\n    one,\n    tw‸o,\n)\n"
	expect_pick(t, src, .Python, true, "two", obj = A)
	expect_pick(t, src, .Python, false, "two,", obj = A)
	expect_pick(t, "call(\n    on‸e,\n    two,\n)\n", .Python, false, "one,\n    ", obj = A)
	expect_pick(t, "package x\n\nf :: proc() {\n\tg(a, h(b‸, 1))\n}\n", .Odin, true, "b", obj = A)
	expect_pick(t, "{\"a\": [1, 2‸, 3]}\n", .Json, true, "2", obj = A)
	expect_pick(t, "{\"a\": [1, 2, 3], \"b‸\": 4}\n", .Json, false, ", \"b\": 4", obj = A)
	expect_pick(t, "f(\"çà\", \"🙂‸\")\n", .Python, true, "\"🙂\"", obj = A)
	expect_pick(t, "foo(a, ‸b)", .Javascript, false, ", b", obj = A) // the end of the file
	// Not in a list: a block, a bracket itself, a statement.
	_, res := pick_function("fn f() {\n    let x = 1;‸\n    g();\n}\n", .Rust, true, obj = A)
	testing.expect_value(t, res, Object_Result.None)
	_, res = pick_function("fn f() { g‸(a); }\n", .Rust, true, obj = A)
	testing.expect_value(t, res, Object_Result.None)
	_, res = pick_function("a | b‸ | c\n", .Bash, true, obj = A)
	testing.expect_value(t, res, Object_Result.None)
}

// The nodes around the cursor for the S picker: innermost first, each range once,
// without the file's node, blanks at their ends left out.
@(test)
test_enclosing_ranges :: proc(t: ^testing.T) {
	text, at := cursor_text("fn f(o: &O) {\n    if o.mo‸de {\n        g();\n    }\n}\n")
	tree := select_parse(text, .Rust)
	defer ts_tree_delete(tree)
	out := make([dynamic]Syntax_Range, context.temp_allocator)
	enclosing_ranges(tree, text, at, at + 1, &out)
	got := make([dynamic]string, context.temp_allocator)
	for r in out {
		append(&got, string(text[r.start:r.end]))
	}
	want := []string{"mode", "o.mode", "if o.mode {\n        g();\n    }", "{\n    if o.mode {\n        g();\n    }\n}", "fn f(o: &O) {\n    if o.mode {\n        g();\n    }\n}"}
	testing.expectf(t, len(got) == len(want), "got %q", got[:])
	for w, i in want {
		if i < len(got) {
			testing.expectf(t, got[i] == w, "range %d: got %q, want %q", i, got[i], w)
		}
	}
	// Markdown: the nodes' line breaks are left out; no tree, no ranges.
	md, mat := cursor_text("# Title\n\nSome te‸xt here.\n")
	mtree := select_parse(md, .Markdown)
	defer ts_tree_delete(mtree)
	clear(&out)
	enclosing_ranges(mtree, md, mat, mat + 1, &out)
	testing.expect(t, len(out) > 0 && string(md[out[0].start:out[0].end]) == "Some text here.")
	clear(&out)
	enclosing_ranges(nil, md, mat, mat + 1, &out)
	testing.expect_value(t, len(out), 0)
	testing.expect(t, select_parse(md, .None) == nil)
}
