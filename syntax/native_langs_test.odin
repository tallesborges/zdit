package syntax

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Swift, Objective-C, C++, Kotlin, and Java (syntax/languages.manifest): highlighting,
// file names and fences, Objective-C .h detection, symbols, and signatures.

@(private = "file")
Tok :: struct {
	ctx:  string, // the first occurrence of this text...
	sub:  string, // ...and in it, the first occurrence of this text...
	kind: Kind, // ...is fully covered by this kind
}

@(private = "file")
check_toks :: proc(t: ^testing.T, text: string, spans: []Span, toks: []Tok, loc := #caller_location) {
	for tk in toks {
		c := strings.index(text, tk.ctx)
		if !testing.expectf(t, c >= 0, "%q not found", tk.ctx, loc = loc) {
			continue
		}
		s := strings.index(text[c:c + len(tk.ctx)], tk.sub)
		if !testing.expectf(t, s >= 0, "%q not in %q", tk.sub, tk.ctx, loc = loc) {
			continue
		}
		off := c + s
		for b in off ..< off + len(tk.sub) {
			got := Kind.Plain
			for sp in spans {
				if int(sp.start) <= b && b < int(sp.end) {
					got = sp.kind
					break
				}
			}
			if got != tk.kind {
				testing.expectf(t, false, "%q in %q, byte %d: got %v, want %v", tk.sub, tk.ctx, b - off, got, tk.kind, loc = loc)
				break
			}
		}
	}
	prev := u32(0)
	for sp in spans {
		testing.expect(t, sp.start >= prev && sp.start < sp.end && int(sp.end) <= len(text), "spans overlap or are out of range", loc = loc)
		testing.expect(t, text[sp.start] & 0xC0 != 0x80, "span starts inside a UTF-8 sequence", loc = loc)
		testing.expect(t, int(sp.end) == len(text) || text[sp.end] & 0xC0 != 0x80, "span ends inside a UTF-8 sequence", loc = loc)
		prev = sp.end
	}
}

@(private = "file")
check_file :: proc(t: ^testing.T, name: string, lang: Language, toks: []Tok, loc := #caller_location) {
	text, err := os.read_entire_file(fmt.tprintf("%s/testdata/%s", #directory, name), context.allocator)
	testing.expect(t, err == nil, loc = loc)
	defer delete(text)
	testing.expect_value(t, language_for_path(name), lang, loc = loc)
	ctx: Context
	defer context_destroy(&ctx)
	spans := highlight(&ctx, text, lang)
	defer delete(spans)
	testing.expectf(t, len(spans) > 0, "%v: no spans (%s)", lang, ctx.error, loc = loc)
	check_toks(t, string(text), spans, toks, loc)
}

@(test)
test_swift_highlight :: proc(t: ^testing.T) {
	check_file(t, "sample.swift", .Swift, {
		{"// Größe: a comment with UTF-8 before code", "// Größe: a comment with UTF-8 before code", .Comment},
		{"import Foundation", "import", .Keyword},
		{"/// A point.", "/// A point.", .Comment},
		{"@MainActor", "@MainActor", .Attribute},
		{"public struct Point", "public", .Keyword},
		{"public struct Point", "struct", .Keyword},
		{"public struct Point", "Point", .Type},
		{"var x: Double = 0", "x", .Property},
		{"var x: Double = 0", "Double", .Type},
		{"var x: Double = 0", "0", .Number},
		{"let label: String?", "?", .Operator}, // optional type
		{"init(x: Double", "init", .Keyword},
		{"String? = nil", "nil", .Constant},
		{"self.x = x", "self", .Constant},
		{"func length", "func", .Keyword},
		{"func length", "length", .Function},
		{"scale: Double = 1.5", "1.5", .Number},
		{") -> Double {\n        return", "->", .Operator},
		{"return x * scale", "return", .Keyword},
		{"protocol Shape", "protocol", .Keyword},
		{"enum Direction", "enum", .Keyword},
		{"case north", "case", .Keyword},
		{"extension Point", "extension", .Keyword},
		// String interpolation: the text is a string, \( and ) markup, the inside code.
		{`"héllo \(label`, `"héllo `, .String},
		{`\(label`, `\(`, .Markup},
		{`\(label`, "label", .Plain},
		{`label ?? "none"`, "??", .Operator},
		{`?? "none"`, `"none"`, .String},
		{`"none")\n"`, `\n`, .Escape},
		{"final class Store", "final", .Keyword},
		{"final class Store", "Store", .Type},
		{"async throws", "async", .Keyword},
		{"async throws", "throws", .Keyword},
		{"guard let", "guard", .Keyword},
		{"isEmpty == false", "false", .Constant},
		{`print("count`, "print", .Function},
		{"actor Counter", "actor", .Keyword},
		{"actor Counter", "Counter", .Type},
		{"typealias Handler", "typealias", .Keyword},
		{"Point.origin()", "Point", .Type},
		{"Point.origin()", "origin", .Function},
		{"0..<3", "..<", .Operator},
		{"where i > 0", "where", .Keyword},
	})
}

@(test)
test_objc_highlight :: proc(t: ^testing.T) {
	check_file(t, "sample.m", .Objc, {
		{"// Größe: a comment with UTF-8 before code", "// Größe: a comment with UTF-8 before code", .Comment},
		{"#import <Foundation", "#import", .Keyword},
		{"<Foundation/Foundation.h>", "<Foundation/Foundation.h>", .String},
		{"#define MAX_ITEMS", "MAX_ITEMS", .Constant},
		{"@protocol Shape", "@protocol", .Keyword},
		{"<NSObject>", "<", .Punctuation}, // a protocol list
		{"@required", "@required", .Keyword},
		{"@optional", "@optional", .Keyword},
		{"- (double)area;", "-", .Keyword},
		{"- (double)area;", "double", .Type},
		{"- (double)area;", "area", .Function},
		{"shapeWithName:(NSString", "shapeWithName:", .Function},
		{"(NSString *)name", "NSString", .Type},
		{"@interface Point :", "@interface", .Keyword},
		{"@interface Point :", "Point", .Type},
		{"@property (nonatomic", "@property", .Keyword},
		{"(nonatomic", "nonatomic", .Constant},
		{"(Debug)", "Debug", .Namespace},
		{"@implementation Point", "@implementation", .Keyword},
		{"self = [super init]", "self", .Constant},
		{"self = [super init]", "super", .Constant},
		{"self = [super init]", "init", .Function}, // a message, not a type
		{"if (self)", "if", .Keyword},
		{"return 0.0", "0.0", .Number},
		{`NSLog(@"héllo`, "NSLog", .Function},
		{`@"héllo`, "@", .Markup},
		{`"héllo %@`, `"héllo %@`, .String},
		{`%@\n"`, `\n`, .Escape},
		{"[Point alloc]", "alloc", .Function},
		{"static int helper", "static", .Keyword},
		{"static int helper", "helper", .Function},
		{"i < count", "<", .Operator}, // a comparison, not a protocol list
		{"i++", "++", .Operator},
	})
}

@(test)
test_cpp_highlight :: proc(t: ^testing.T) {
	check_file(t, "sample.cpp", .Cpp, {
		{"// Größe: a comment with UTF-8 before code", "// Größe: a comment with UTF-8 before code", .Comment},
		{"#include <vector>", "#include", .Keyword},
		{"#include <vector>", "<vector>", .String},
		{"#define MAX_ITEMS", "MAX_ITEMS", .Constant},
		{"namespace demo::geo {", "namespace", .Keyword},
		{"namespace demo::geo {", "demo", .Namespace},
		{"namespace demo::geo {", "geo", .Namespace},
		{"/* A point. */", "/* A point. */", .Comment},
		{"template <typename T>", "template", .Keyword},
		{"template <typename T>", "typename", .Keyword},
		{"class Point : public Shape", "class", .Keyword},
		{"class Point : public Shape", "Point", .Type},
		{"class Point : public Shape", "public", .Keyword},
		{"class Point : public Shape", "Shape", .Type},
		{"explicit Point(T x)", "explicit", .Keyword},
		{"explicit Point(T x)", "Point", .Function}, // constructor
		{"virtual ~Point()", "virtual", .Keyword},
		{"~Point()", "Point", .Function}, // destructor
		{"= default", "default", .Keyword},
		{"T length(double", "length", .Function},
		{"T length(double", "double", .Type},
		{"const override", "const", .Keyword},
		{"const override", "override", .Keyword},
		{"private:", "private", .Keyword},
		{"T x_;", "x_", .Property},
		{"struct Pair", "struct", .Keyword},
		{"struct Pair", "Pair", .Type},
		{"enum class Direction", "enum", .Keyword},
		{"auto make(int count)", "auto", .Type},
		{"auto make(int count)", "make", .Function},
		{"-> std::vector", "std", .Namespace},
		{"-> std::vector", "vector", .Type},
		{"++i", "++", .Operator},
		{"out.push_back", "push_back", .Function},
		{`"héllo\n"`, `"héllo`, .String},
		{`"héllo\n"`, `\n`, .Escape},
		{`R"(raw \n text)"`, `R"(raw \n text)"`, .String}, // no escapes in a raw string
		{"nullptr", "nullptr", .Constant},
		{"// namespace demo::geo", "// namespace demo::geo", .Comment},
		{"demo::geo::make(MAX_ITEMS)", "make", .Function},
		{"demo::geo::make(MAX_ITEMS)", "MAX_ITEMS", .Constant},
		{"std::printf", "printf", .Function},
		{"return 0;", "0", .Number},
	})
}

@(test)
test_kotlin_highlight :: proc(t: ^testing.T) {
	check_file(t, "sample.kt", .Kotlin, {
		{"// Größe: a comment with UTF-8 before code", "// Größe: a comment with UTF-8 before code", .Comment},
		{"package com.example.demo", "package", .Keyword},
		{"package com.example.demo", "com", .Plain},
		{"import kotlin", "import", .Keyword},
		{"/** A point. */", "/** A point. */", .Comment},
		{"@JvmInline", "@JvmInline", .Attribute},
		{"data class Point", "data", .Keyword},
		{"data class Point", "class", .Keyword},
		{"data class Point", "Point", .Type},
		{"(val x: Double", "val", .Keyword},
		{"(val x: Double", "x", .Property},
		{"(val x: Double", "Double", .Type},
		{"y: Double = 1.5", "1.5", .Number},
		{"fun length()", "fun", .Keyword},
		{"fun length()", "length", .Function},
		{"sqrt(x", "sqrt", .Function},
		{"companion object", "companion", .Keyword},
		{"companion object", "object", .Keyword},
		{"const val MAX_ITEMS", "const", .Keyword},
		{"interface Shape", "interface", .Keyword},
		{"interface Shape", "Shape", .Type},
		{"enum class Direction", "enum", .Keyword},
		{"{ NORTH, SOUTH }", "NORTH", .Constant},
		{"object Registry", "Registry", .Type},
		{"mutableListOf<String>", "mutableListOf", .Function},
		{"mutableListOf<String>", "String", .Type},
		{"sealed class Result<out T>", "sealed", .Keyword},
		{"sealed class Result<out T>", "out", .Keyword},
		{"List<T>.second()", "second", .Function}, // after a receiver type
		{"getOrNull(1)", "getOrNull", .Function},
		{"suspend fun greet", "suspend", .Keyword},
		{"suspend fun greet", "greet", .Function}, // after a modifier
		{"name: String?, count", "String", .Type},
		{"count: Int = 3", "3", .Number},
		// Null safety.
		{"name?.uppercase()", "?.", .Operator},
		{"name?.uppercase()", "uppercase", .Function},
		{`?: "none"`, "?:", .Operator},
		{`?: "none"`, `"none"`, .String},
		{"name != null", "!=", .Operator},
		{"name != null", "null", .Constant},
		{"return name!!", "return", .Keyword},
		{"return name!!", "!!", .Operator},
		// String templates: $ and ${ } are markup, the names and expressions code.
		{`println("héllo $label`, "println", .Function},
		{`"héllo $label`, `"héllo `, .String},
		{"$label:", "$", .Markup},
		{"$label:", "label", .Plain},
		{"${count + 1}", "${", .Markup},
		{"${count + 1}", "count", .Plain},
		{"${count + 1}", "1", .Number},
		{"${count + 1}", "}", .Markup},
	})

	// Gradle Kotlin scripts are Kotlin.
	testing.expect_value(t, language_for_path("app/build.gradle.kts"), Language.Kotlin)
	gradle := "plugins {\n    kotlin(\"jvm\") version \"2.0.0\"\n}\ndependencies {\n    implementation(\"com.example:lib:1.0\")\n}\n"
	ctx: Context
	defer context_destroy(&ctx)
	spans := highlight(&ctx, transmute([]u8)gradle, .Kotlin)
	defer delete(spans)
	check_toks(t, gradle, spans, {
		{"plugins {", "plugins", .Function},
		{`kotlin("jvm")`, "kotlin", .Function},
		{`kotlin("jvm")`, `"jvm"`, .String},
		{`implementation("com`, "implementation", .Function},
		{`"com.example:lib:1.0"`, `"com.example:lib:1.0"`, .String},
	})
}

@(test)
test_java_highlight :: proc(t: ^testing.T) {
	check_file(t, "sample.java", .Java, {
		{"// Größe: a comment with UTF-8 before code", "// Größe: a comment with UTF-8 before code", .Comment},
		{"package com.example", "package", .Keyword},
		{"import java.util.List", "import", .Keyword},
		{"/** A point. */", "/** A point. */", .Comment},
		{`@SuppressWarnings("unchecked")`, "@SuppressWarnings", .Attribute},
		{`@SuppressWarnings("unchecked")`, `"unchecked"`, .String},
		{"public final class Point", "public", .Keyword},
		{"public final class Point", "final", .Keyword},
		{"public final class Point", "class", .Keyword},
		{"public final class Point", "Point", .Type},
		// Generics.
		{"<T extends Comparable<T>>", "T", .Type},
		{"<T extends Comparable<T>>", "extends", .Keyword},
		{"<T extends Comparable<T>>", "Comparable", .Type},
		{"implements Shape", "implements", .Keyword},
		{"static final int MAX_ITEMS = 16", "int", .Type},
		{"static final int MAX_ITEMS = 16", "MAX_ITEMS", .Constant},
		{"static final int MAX_ITEMS = 16", "=", .Operator},
		{"static final int MAX_ITEMS = 16", "16", .Number},
		{"public Point(double x)", "Point", .Type}, // constructor
		{"this.x = x", "this", .Constant},
		{"this.x = x", "=", .Operator},
		{"@Override", "@Override", .Attribute},
		{"public double area()", "double", .Type},
		{"public double area()", "area", .Function},
		{"x * 1.5", "*", .Operator},
		{"x * 1.5", "1.5", .Number},
		{"<K> Map<K, List<T>> group", "Map", .Type},
		{"<K> Map<K, List<T>> group", "group", .Function},
		{"throws Exception", "throws", .Keyword},
		{"throws Exception", "Exception", .Type},
		{`"héllo\n"`, `"héllo`, .String},
		{`"héllo\n"`, `\n`, .Escape},
		{"items == null || limit", "==", .Operator},
		{"items == null || limit", "null", .Constant},
		{"items == null || limit", "||", .Operator},
		{"System.out.println", "System", .Type},
		{"System.out.println", "println", .Function},
		{"label + items", "+", .Operator},
		{"static class Inner", "Inner", .Type},
		{"interface Shape", "interface", .Keyword},
		{"{ NORTH, SOUTH }", "NORTH", .Constant},
		{"record Pair", "record", .Keyword},
		{"record Pair", "Pair", .Type},
	})
}

@(test)
test_native_detection :: proc(t: ^testing.T) {
	testing.expect_value(t, language_for_path("Sources/App/Point.swift"), Language.Swift)
	testing.expect_value(t, language_for_path("Point.m"), Language.Objc)
	testing.expect_value(t, language_for_path("Point.mm"), Language.None) // Objective-C++: not mapped
	testing.expect_value(t, language_for_path("Point.h"), Language.None) // by name alone
	for ext in ([]string{"cpp", "cc", "cxx", "hpp", "hh", "hxx", "CPP"}) {
		testing.expectf(t, language_for_path(fmt.tprintf("src/geo.%s", ext)) == .Cpp, ".%s is not C++", ext)
	}
	testing.expect_value(t, language_for_path("main.c"), Language.None) // C is not a language here
	testing.expect_value(t, language_for_path("App.kt"), Language.Kotlin)
	testing.expect_value(t, language_for_path("script.kts"), Language.Kotlin)
	testing.expect_value(t, language_for_path("build.gradle"), Language.None) // Groovy
	testing.expect_value(t, language_for_path("Main.java"), Language.Java)
	testing.expect_value(t, language_for_path("Main.class"), Language.None)

	// A .h file is Objective-C only when its text has Objective-C declarations.
	h :: proc(path, text: string) -> Language {
		return language_for_file(path, transmute([]u8)text)
	}
	testing.expect_value(t, h("Point.h", "#import <Foundation/Foundation.h>\n\n@interface Point : NSObject\n@end\n"), Language.Objc)
	testing.expect_value(t, h("Shape.h", "  @protocol Shape;\n"), Language.Objc) // indented, forward declaration
	testing.expect_value(t, h("Fwd.h", "@class Point;\n"), Language.Objc)
	testing.expect_value(t, h("Mod.h", "@import Foundation;\n"), Language.Objc)
	testing.expect_value(t, h("POINT.H", "@interface Point\n@end\n"), Language.Objc)
	testing.expect_value(t, h("Umbrella.h", "#import <Kit/Point.h>\n#import <Kit/Shape.h>\n"), Language.None)
	testing.expect_value(t, h("vec.h", "#pragma once\nstruct vec { int x; };\n"), Language.None) // C
	testing.expect_value(t, h("geo.h", "namespace geo {\nclass Point {};\n}\n"), Language.None) // C++
	testing.expect_value(t, h("doc.h", "// see @interface Point\n/* @protocol */\n"), Language.None)
	testing.expect_value(t, h("odd.h", "@interfaces\n@classy\n"), Language.None)
	testing.expect_value(t, h("geo.hpp", "@interface Point\n"), Language.Cpp) // the name decides first
	testing.expect_value(t, h("Point.mm", "@interface Point\n@end\n"), Language.None)
	testing.expect(t, language_from_text("Kit/Point.h"))
	testing.expect(t, language_from_text("tools/run"))
	testing.expect(t, !language_from_text("main.c"))
	testing.expect(t, !language_from_text("geo.hpp"))

	// Markdown fences.
	for name in ([]string{"swift"}) {
		testing.expect_value(t, language_for_fence(name), Language.Swift)
	}
	for name in ([]string{"objc", "objective-c", "Objective-C", "objectivec"}) {
		testing.expectf(t, language_for_fence(name) == .Objc, "fence %s", name)
	}
	for name in ([]string{"kotlin", "kt", "kts"}) {
		testing.expectf(t, language_for_fence(name) == .Kotlin, "fence %s", name)
	}
	testing.expect_value(t, language_for_fence("java"), Language.Java)
	testing.expect_value(t, language_for_fence("cpp"), Language.Cpp)
	testing.expect_value(t, language_for_fence("C++"), Language.Cpp)
	for name in ([]string{"c", "h", "mm", "objcpp", "objective-c++", "groovy"}) {
		testing.expectf(t, language_for_fence(name) == .None, "fence %s", name)
	}
}

// Fences in these languages get their colors in Markdown.
@(test)
test_markdown_native_fences :: proc(t: ^testing.T) {
	md := "# Code\n\n```swift\nfunc f() -> Int { 1 }\n```\n\n```objective-c\n@interface A : NSObject\n@end\n```\n\n" +
		"```kotlin\nfun g(x: Int?) = x ?: 0\n```\n\n```java\npublic class B {}\n```\n\n```c++\ntemplate <typename T> T h(T x);\n```\n\n```c\nint plain;\n```\n"
	ctx: Context
	defer context_destroy(&ctx)
	spans := highlight(&ctx, transmute([]u8)md, .Markdown)
	defer delete(spans)
	check_toks(t, md, spans, {
		{"func f()", "func", .Keyword},
		{"f() -> Int", "f", .Function},
		{"@interface A", "@interface", .Keyword},
		{"@interface A", "A", .Type},
		{"fun g(x: Int?)", "fun", .Keyword},
		{"x ?: 0", "?:", .Operator},
		{"public class B", "public", .Keyword},
		{"public class B", "B", .Type},
		{"template <typename T>", "template", .Keyword},
		{"template <typename T>", "typename", .Keyword},
		{"int plain;", "int plain;", .Code}, // no C grammar: the plain code color
	})
}

// "Kind name<parent signature" per symbol.
@(private = "file")
sym_dump :: proc(text: string, lang: Language) -> string {
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	list, ok := symbols(&ctx, transmute([]u8)text, lang, context.temp_allocator)
	if !ok {
		return "not ok"
	}
	b := strings.builder_make(context.temp_allocator)
	for s in list {
		parent := "-"
		if s.parent >= 0 {
			p := list[s.parent]
			parent = text[p.name_start:p.name_end]
		}
		fmt.sbprintf(&b, "%v %s<%s %s\n", s.kind, text[s.name_start:s.name_end], parent, signature(transmute([]u8)text, s, lang, context.temp_allocator))
	}
	return strings.to_string(b)
}

@(private = "file")
sym_file :: proc(name: string, lang: Language) -> string {
	text, err := os.read_entire_file(fmt.tprintf("%s/testdata/%s", #directory, name), context.temp_allocator)
	if err != nil {
		return "cannot read"
	}
	return sym_dump(string(text), lang)
}

@(test)
test_native_symbols :: proc(t: ^testing.T) {
	testing.expect(t, symbols_supported(.Swift) && symbols_supported(.Objc) && symbols_supported(.Kotlin) && symbols_supported(.Java))
	testing.expect(t, !symbols_supported(.Cpp)) // C++: highlighting only

	// Swift: an extension is an impl; functions in a type are methods; init is listed.
	testing.expect_value(t, sym_file("sample.swift", .Swift), `Struct Point<- 
Method init<Point (x: Double, label: String? = nil)
Method length<Point (scale: Double = 1.5) -> Double
Method origin<Point () -> Point
Interface Shape<- 
Method area<Shape () -> Double
Enum Direction<- 
Impl Point<- 
Method area<Point () -> Double
Class Store<- 
Method fetch<Store (_ key: String) async throws -> Item?
Class Counter<- 
Method bump<Counter ()
Type Handler<- 
Function main<- ()
`)
	// A function in a function stays a function; generic parameters lead the signature.
	testing.expect_value(t, sym_dump("enum D {\n    case a\n    func f<T>(x: T) -> [T] { [x] }\n}\nfunc top() {\n    func local() {}\n}\n", .Swift), `Enum D<- 
Method f<D <T>(x: T) -> [T]
Function top<- ()
Function local<top ()
`)

	// Kotlin: an enum class is an enum; companion object members are methods of the class.
	testing.expect_value(t, sym_file("sample.kt", .Kotlin), `Class Point<- 
Method length<Point (): Double
Method origin<Point ()
Interface Shape<- 
Method area<Shape (): Double
Enum Direction<- 
Class Registry<- 
Class Result<- 
Function second<- (): T?
Function greet<- (name: String?, count: Int = 3): String
`)

	testing.expect_value(t, sym_file("sample.java", .Java), `Class Point<- 
Method Point<Point (double x)
Method area<Point ()
Method group<Point (List<T> items, int limit)
Class Inner<Point 
Interface Shape<- 
Method area<Shape ()
Enum Direction<- 
Class Pair<- (A first, B second)
`)

	// Objective-C: the name is the first selector part; the signature has the rest.
	testing.expect_value(t, sym_file("sample.m", .Objc), `Interface Shape<- 
Method area<Shape 
Method shapeWithName<Shape :(NSString *)name size:(CGFloat)size
Class Point<- 
Method initWithX<Point :(double)x y:(double)y
Impl Point<- 
Method debugLabel<Point 
Impl Point<- 
Method initWithX<Point :(double)x y:(double)y
Method area<Point 
Method shapeWithName<Point :(NSString *)name size:(CGFloat)size
Function helper<- (int count)
`)
	// An Objective-C header found by its text gets the same symbols.
	header := "#import <Foundation/Foundation.h>\n\n@interface Shape : NSObject\n- (void)drawIn:(CGRect)rect;\n@end\n"
	lang := language_for_file("Kit/Shape.h", transmute([]u8)header)
	testing.expect_value(t, lang, Language.Objc)
	testing.expect_value(t, sym_dump(header, lang), "Class Shape<- \nMethod drawIn<Shape :(CGRect)rect\n")
}

// Signatures drop comments: Swift and Kotlin block comments nest, Java ones do not.
@(test)
test_native_signatures :: proc(t: ^testing.T) {
	testing.expect_value(t, sym_dump("class A { void f(int a /* x /* y */, int b) {} }\n", .Java), "Class A<- \nMethod f<A (int a , int b)\n")
	testing.expect_value(t, sym_dump("fun g(a: Int /* x /* y */ z */, b: Int) {}\n", .Kotlin), "Function g<- (a: Int , b: Int)\n")
	testing.expect_value(t, sym_dump("func h(a: Int, // the first\n       b: Int) {}\n", .Swift), "Function h<- (a: Int, b: Int)\n")
}
