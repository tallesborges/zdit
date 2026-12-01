package navcore

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// The shared table parser and layout (md_table.odin): which lines are tables, what the
// cells show, column widths and wrapping, alignment, the plain-text cases, and the source
// mapping the hosts move and select with.

@(private = "file")
md_doc :: proc(src: string) -> ^Document {
	return doc_from_bytes(strings.clone("t.md"), transmute([]u8)strings.clone(src))
}

// The layout as text, one string per row (trailing blanks cut).
@(private = "file")
md_rows_text :: proc(t: ^Md_Table) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for r in t.rows {
		cells := make([dynamic]rune, context.temp_allocator)
		for g in t.glyphs[r.lo:r.hi] {
			for len(cells) <= g.col {
				append(&cells, ' ')
			}
			cells[g.col] = g.ch
		}
		append(&out, strings.trim_right(utf8.runes_to_string(cells[:], context.temp_allocator), " "))
	}
	return out[:]
}

@(test)
test_md_tables_find :: proc(t: ^testing.T) {
	d := md_doc(
		"Intro text\n" +
		"| A | B |\n" +
		"|---|:-:|\n" +
		"| 1 | 2 |\n" +
		"3 | 4\n" +
		"\n" +
		"```md\n" +
		"| C | D |\n" +
		"|---|---|\n" +
		"```\n" +
		"    | E | F |\n" +
		"    |---|---|\n" +
		"> | G | H |\n" +
		"> |---|---|\n" +
		"| I | J |\n" +
		"|---|---|---|\n" +
		"| K |\n" +
		"|---|\n",
	)
	defer doc_destroy(d)
	found := make([dynamic][2]int, context.temp_allocator)
	md_tables_find(d, 0, line_count(d) - 1, &found)
	// The first table (a row without outer pipes counts); the last one-column table. Not:
	// fenced, indented code, quoted, or a delimiter row with another cell count.
	testing.expect_value(t, len(found), 2)
	testing.expect_value(t, found[0], [2]int{1, 4})
	testing.expect_value(t, found[1], [2]int{16, 17})
	first, last, ok := md_table_lines_at(d, 3)
	testing.expect(t, ok && first == 1 && last == 4)
	_, _, ok = md_table_lines_at(d, 7)
	testing.expect(t, !ok) // in the fence
}

@(test)
test_md_table_cells_and_inline :: proc(t: ^testing.T) {
	src :=
		"| Name | Note |\n" +
		"|------|------|\n" +
		"| `a \\| b` | x \\| y |\n" +
		"| **Bold** | see [the docs](https://example.com/docs) and <https://example.org> |\n"
	d := md_doc(src)
	defer doc_destroy(d)
	tb, ok := md_table_layout(d, 0, 3, 80)
	defer md_table_destroy(&tb)
	testing.expect(t, ok)
	rows := md_rows_text(&tb)
	testing.expect_value(t, len(rows), 4)
	testing.expect_value(t, rows[0], "Name  │ Note")
	testing.expect_value(t, rows[1], "──────┼─────────────────────────────────────")
	testing.expect_value(t, rows[2], "a | b │ x | y")
	testing.expect_value(t, rows[3], "Bold  │ see the docs and https://example.org")
	// Styles and links: the code span, the strong text, the two links.
	style_of :: proc(tb: ^Md_Table, d: ^Document, s: string) -> Md_Style {
		at := strings.index(string(d.text), s)
		return tb.glyphs[md_table_glyph(tb, at)].style
	}
	testing.expect_value(t, style_of(&tb, d, "a \\|"), Md_Style.Code)
	testing.expect_value(t, style_of(&tb, d, "Bold"), Md_Style.Strong)
	testing.expect_value(t, style_of(&tb, d, "the docs"), Md_Style.Link)
	testing.expect_value(t, len(tb.links), 2)
	l := tb.links[0]
	testing.expect_value(t, string(d.text[l.label[0]:l.label[1]]), "the docs")
	testing.expect_value(t, string(d.text[l.dest[0]:l.dest[1]]), "https://example.com/docs")
	testing.expect_value(t, md_link_kind(string(d.text[l.dest[0]:l.dest[1]])), Md_Link_Kind.Web)
	// The escaped pipe in code shows the pipe's own byte, the backslash is hidden.
	bar := strings.index(string(d.text), "\\| b") + 1
	testing.expect(t, md_table_glyph(&tb, bar) >= 0 && md_table_glyph(&tb, bar - 1) < 0)
}

@(test)
test_md_link_kinds :: proc(t: ^testing.T) {
	testing.expect_value(t, md_link_kind("https://example.com"), Md_Link_Kind.Web)
	testing.expect_value(t, md_link_kind("HTTP://example.com"), Md_Link_Kind.Web)
	testing.expect_value(t, md_link_kind("src/app.odin"), Md_Link_Kind.Path)
	testing.expect_value(t, md_link_kind("app.odin:12"), Md_Link_Kind.Path)
	testing.expect_value(t, md_link_kind("/abs/path.md#L3"), Md_Link_Kind.Path)
	testing.expect_value(t, md_link_kind("mailto:a@example.com"), Md_Link_Kind.Other)
	testing.expect_value(t, md_link_kind("javascript:alert(1)"), Md_Link_Kind.Other)
	testing.expect_value(t, md_link_kind("file:///etc/hosts"), Md_Link_Kind.Other)
	testing.expect_value(t, md_link_kind("#section"), Md_Link_Kind.Other)
}

@(test)
test_md_table_widths_wrap_align :: proc(t: ^testing.T) {
	src :=
		"| Key | Left | Mid | Right |\n" +
		"|-----|:-----|:---:|------:|\n" +
		"| a | one two three four five six | m | 7 |\n"
	d := md_doc(src)
	defer doc_destroy(d)
	// Wide: natural widths, one row each.
	wide, ok := md_table_layout(d, 0, 2, 80)
	defer md_table_destroy(&wide)
	testing.expect(t, ok)
	testing.expect_value(t, wide.widths[1], len("one two three four five six"))
	testing.expect_value(t, len(wide.rows), 3)
	// Narrow (32 cells): the long column wraps at spaces, the short ones keep their
	// width; Mid is centered, Right right-aligned.
	narrow, ok2 := md_table_layout(d, 0, 2, 32)
	defer md_table_destroy(&narrow)
	testing.expect(t, ok2)
	testing.expect(t, narrow.width <= 32, fmt.tprint(narrow.width))
	rows := md_rows_text(&narrow)
	for r in rows {
		testing.expectf(t, utf8.rune_count(r) <= 32, "row wider than 32: %q", r)
	}
	testing.expect_value(t, rows[0], "Key │ Left         │ Mid │ Right")
	testing.expect_value(t, rows[2], "a   │ one two      │  m  │     7")
	testing.expect_value(t, rows[3], "    │ three four   │     │")
	testing.expect_value(t, rows[4], "    │ five six     │     │")
	// Every row after the first of a wrapped line draws its │ without a byte.
	for g in narrow.glyphs[narrow.rows[3].lo:narrow.rows[3].hi] {
		if g.style == .Border {
			testing.expect_value(t, g.pos, -1)
		}
	}
	// Too narrow for MD_MIN_COL cells a column: not laid out.
	_, fits := md_table_layout(d, 0, 2, 4 * MD_MIN_COL + 3 * MD_SEP - 1)
	testing.expect(t, !fits)
	tight, fits2 := md_table_layout(d, 0, 2, 4 * MD_MIN_COL + 3 * MD_SEP)
	defer md_table_destroy(&tight)
	testing.expect(t, fits2)
	// A long word breaks inside itself only when the column is narrower than it.
	tight_rows := md_rows_text(&tight)
	testing.expect_value(t, tight_rows[0], "Key │ Lef │ Mid │ Rig")
	testing.expect_value(t, tight_rows[1], "    │ t   │     │  ht")
	testing.expect_value(t, tight_rows[3], "a   │ one │  m  │   7")
}

@(test)
test_md_table_extra_cells_plain :: proc(t: ^testing.T) {
	d := md_doc("| A | B |\n|---|---|\n| 1 | 2 | 3 |\n")
	defer doc_destroy(d)
	_, ok := md_table_layout(d, 0, 2, 80)
	testing.expect(t, !ok) // the third cell would be hidden: text instead
	f := md_doc("| A | B |\n|---|---|\n| 1 |\n")
	defer doc_destroy(f)
	tb, ok2 := md_table_layout(f, 0, 2, 80)
	defer md_table_destroy(&tb)
	testing.expect(t, ok2) // fewer cells: empty ones
	testing.expect_value(t, md_rows_text(&tb)[2], "1 │")
}

// The source mapping: every byte shown maps to its row and column and back; hidden
// bytes show at the nearest shown byte of their line; two links with the same label
// keep their own source.
@(test)
test_md_table_mapping :: proc(t: ^testing.T) {
	src :=
		"| Link | Other |\n" +
		"|---|---|\n" +
		"| [same](https://example.com/a) | x |\n" +
		"| [same](https://example.com/b) | a long cell that wraps here |\n"
	d := md_doc(src)
	defer doc_destroy(d)
	tb, ok := md_table_layout(d, 0, 3, 24)
	defer md_table_destroy(&tb)
	testing.expect(t, ok)
	for gi in tb.order {
		g := tb.glyphs[gi]
		testing.expect_value(t, md_table_glyph(&tb, g.pos), gi)
		testing.expect_value(t, md_table_row_of(&tb, g.pos), g.row)
		testing.expect_value(t, md_table_col(&tb, g.pos), g.col)
		testing.expect_value(t, md_table_at(&tb, g.row, g.col), g.pos)
	}
	text := string(d.text)
	a := strings.index(text, "example.com/a")
	b := strings.index(text, "example.com/b")
	la, lb := md_table_link_at(&tb, a), md_table_link_at(&tb, b)
	testing.expect(t, la >= 0 && lb >= 0 && la != lb)
	// A byte of a hidden target shows on its link's label, forward or back.
	fwd := md_table_show(&tb, a, 1)
	back := md_table_show(&tb, a, -1)
	testing.expect_value(t, md_table_link_at(&tb, back), la)
	testing.expect_value(t, string(d.text[back:back + 1]), "e") // the label's last character
	testing.expect(t, fwd > a && tb.glyphs[md_table_glyph(&tb, fwd)].style == .Border)
	// A cursor in the hidden target is drawn on its own link's label.
	testing.expect_value(t, md_table_link_at(&tb, md_table_cursor(&tb, a)), la)
	testing.expect_value(t, md_table_link_at(&tb, md_table_cursor(&tb, b)), lb)
	testing.expect(t, md_table_glyph(&tb, md_table_cursor(&tb, a)) >= 0)
	// The leading pipe: the first cell's first character.
	l2 := line_start(d, 2)
	testing.expect_value(t, md_table_show(&tb, l2, -1), l2 + 3)
	// A search hit only in the hidden target marks that link's label, not the other.
	marks := [][2]int{{b, b + len("example.com/b")}}
	marked := 0
	for g in tb.glyphs {
		if md_glyph_marked(&tb, g, marks) {
			testing.expect_value(t, g.link, lb)
			marked += 1
		}
	}
	testing.expect_value(t, marked, len("same"))
	// A hit on the visible label marks only the characters it covers.
	label_b := tb.links[lb].label[0]
	marks = {{label_b, label_b + 2}}
	marked = 0
	for g in tb.glyphs {
		marked += 1 if md_glyph_marked(&tb, g, marks) else 0
	}
	testing.expect_value(t, marked, 2)
}
