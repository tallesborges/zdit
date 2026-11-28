package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Folds through the real key handler: zM closes every declaration, j steps over a
// closed one, zo and za open and close one, a search opens the folds over its match,
// zR opens all. A frame is drawn offscreen (saved as code-folds.png under
// ZDIT_PREVIEW_DIR when set).

@(private = "file")
CART_RS :: `use std::collections::HashMap;

/// A line of a cart: what it is and how many.
pub struct Item {
    pub name: String,
    pub price_cents: u64,
    pub quantity: u32,
}

pub struct Cart {
    items: Vec<Item>,
    coupons: HashMap<String, u8>,
}

impl Cart {
    pub fn new() -> Cart {
        Cart { items: Vec::new(), coupons: HashMap::new() }
    }

    pub fn add(&mut self, item: Item) {
        self.items.push(item);
    }

    pub fn subtotal(&self) -> u64 {
        self.items
            .iter()
            .map(|i| i.price_cents * u64::from(i.quantity))
            .sum()
    }

    pub fn total(&self, coupon: Option<&str>, tax_rate: f64) -> u64 {
        let percent = coupon.and_then(|c| self.coupons.get(c)).copied().unwrap_or(0);
        let discounted = self.subtotal() * u64::from(100 - percent) / 100;
        (discounted as f64 * (1.0 + tax_rate)).round() as u64
    }
}

fn main() {
    let mut cart = Cart::new();
    cart.add(Item { name: "pen".into(), price_cents: 150, quantity: 4 });
    println!("{}", cart.total(None, 0.08));
}
`

@(test)
test_code_folds :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zfolds-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/cart.rs", dir), CART_RS)
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = 16, 32, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, 2000, 1300)}
	settle :: proc(st: ^State) {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			if st.app.review.pending == .None && st.app.review.job == nil {
				break
			}
			time.sleep(2 * time.Millisecond)
		}
		relayout(st)
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
			settle(st)
		}
	}
	line :: proc(app: ^nav.App) -> int {return nav.line_of(app.doc, app.view.cursor) + 1}
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "src/cart.rs"))
	app.mode = .Normal
	relayout(st)

	// zM: every declaration closed; the cursor's own is too.
	type(st, "16G")
	type(st, "zM")
	testing.expect_value(t, line(app), 15) // in `impl Cart`: on its first line
	testing.expect_value(t, nav.fold_summary(app.doc), `["4-8", "10-13", "15-36", "16-18", "20-22", "24-29", "31-35", "38-42"]`)
	// j steps over `impl Cart`; k back; zo opens it, its methods stay closed.
	type(st, "j")
	testing.expect_value(t, line(app), 37)
	type(st, "k")
	testing.expect_value(t, line(app), 15)
	type(st, "zo")
	testing.expect(t, !strings.contains(nav.fold_summary(app.doc), `"15-36"`))
	type(st, "j")
	testing.expect_value(t, line(app), 16)
	type(st, "jjjj") // over `new`, the empty line, `add`, the empty line
	testing.expect_value(t, line(app), 24)
	// za opens `subtotal`; za closes it again.
	type(st, "za")
	testing.expect(t, !strings.contains(nav.fold_summary(app.doc), `"24-29"`))
	type(st, "za")
	testing.expect(t, strings.contains(nav.fold_summary(app.doc), `"24-29"`))
	// A search into `total` opens it.
	type(st, "/round")
	handle_key(st, key_event("\r", "\r", 36, {}))
	settle(st)
	testing.expect_value(t, line(app), 34)
	testing.expect(t, !strings.contains(nav.fold_summary(app.doc), `"31-35"`))
	// The frame: `impl Cart` open with `new`, `add`, and `subtotal` closed, `total`
	// open with the cursor on its match, the struct folds and `main` closed.
	device := MTL.CreateSystemDefaultDevice()
	if device != nil && renderer_init(&st.r, device) {
		glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
		defer delete(st.r.insts)
		png := ""
		if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
			png = fmt.tprintf("%s/code-folds.png", d)
		}
		// Colors first.
		for i := 0; i < 500 && nav.doc_spans(app.doc) == nil; i += 1 {
			nav.app_tick(app)
			time.sleep(5 * time.Millisecond)
		}
		cap := offscreen_capture(t, st, 2000, 1300, png)
		if cap.buffer != nil {
			cap.buffer->release()
		}
	}
	// zR: every line again.
	type(st, "zR")
	testing.expect_value(t, nav.fold_summary(app.doc), `[]`)
}
