package syntax

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// An Odin enum with many members: the name is found once, and fast. The unanchored
// query took minutes on 1,800 members (the cursor tried every member as the name).
@(test)
test_symbols_odin_large_enum :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package demo\n\n@(private)\nBig :: enum u32 {\n")
	for i in 0 ..< 2000 {
		fmt.sbprintf(&b, "\tMEMBER_%d = MEMBER_%d,\n", i, i)
	}
	strings.write_string(&b, "}\n\nFlags :: bit_field u32 {\n")
	for i in 0 ..< 30 {
		fmt.sbprintf(&b, "\tf%d: u32 | 1,\n", i)
	}
	strings.write_string(&b, "}\n")
	text := transmute([]u8)strings.to_string(b)
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	t0 := time.tick_now()
	list, ok := symbols(&ctx, text, .Odin, context.temp_allocator)
	took := time.duration_seconds(time.tick_since(t0))
	testing.expect(t, ok)
	testing.expect_value(t, len(list), 2)
	if len(list) == 2 {
		testing.expect_value(t, string(text[list[0].name_start:list[0].name_end]), "Big")
		testing.expect_value(t, string(text[list[1].name_start:list[1].name_end]), "Flags")
	}
	testing.expectf(t, took < 2, "took %.1f s", took)
}

// With a budget, a query that runs too long stops: no symbols, timed_out set. The next
// call starts a new budget.
@(test)
test_symbols_budget :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 3000 {
		fmt.sbprintf(&b, "fn f_%d() {{ let x = %d; }}\n", i, i)
	}
	text := transmute([]u8)strings.to_string(b)
	ctx := Symbol_Context{budget = 1}
	defer symbol_context_destroy(&ctx)
	list, ok := symbols(&ctx, text, .Rust, context.temp_allocator)
	testing.expect(t, !ok && list == nil)
	testing.expect(t, ctx.timed_out)
	ctx.budget = 30 * time.Second
	list, ok = symbols(&ctx, text, .Rust, context.temp_allocator)
	testing.expect(t, ok && !ctx.timed_out)
	testing.expect_value(t, len(list), 3000)
}
