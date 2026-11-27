package main

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf16"
import CF "core:sys/darwin/CoreFoundation"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

foreign import CoreText "system:CoreText.framework"
foreign import CoreGraphics "system:CoreGraphics.framework"
foreign import CoreFoundation "system:CoreFoundation.framework"

@(objc_class = "NSFont")
NSFont :: struct {
	using _: NS.Object,
}

CGFloat :: f64
CGPoint :: struct {
	x, y: CGFloat,
}
CGSize :: struct {
	width, height: CGFloat,
}
CGRect :: struct {
	origin: CGPoint,
	size:   CGSize,
}
CGGlyph :: u16
CFRange :: struct {
	location, length: int,
}
CTFontRef :: distinct rawptr
CGFontRef :: distinct rawptr
CGDataProviderRef :: distinct rawptr
CGContextRef :: distinct rawptr
CGColorSpaceRef :: distinct rawptr
CFStringRef :: distinct rawptr

@(default_calling_convention = "c")
foreign CoreText {
	CTFontGetAscent :: proc(font: CTFontRef) -> CGFloat ---
	CTFontGetDescent :: proc(font: CTFontRef) -> CGFloat ---
	CTFontGetGlyphsForCharacters :: proc(font: CTFontRef, characters: [^]u16, glyphs: [^]CGGlyph, count: int) -> bool ---
	CTFontGetAdvancesForGlyphs :: proc(font: CTFontRef, orientation: u32, glyphs: [^]CGGlyph, advances: [^]CGSize, count: int) -> f64 ---
	CTFontGetBoundingRectsForGlyphs :: proc(font: CTFontRef, orientation: u32, glyphs: [^]CGGlyph, rects: [^]CGRect, count: int) -> CGRect ---
	CTFontDrawGlyphs :: proc(font: CTFontRef, glyphs: [^]CGGlyph, positions: [^]CGPoint, count: c.size_t, ctx: CGContextRef) ---
	CTFontCreateForString :: proc(current: CTFontRef, str: CFStringRef, range: CFRange) -> CTFontRef ---
	CTFontCreateWithGraphicsFont :: proc(font: CGFontRef, size: CGFloat, mat: rawptr, attrs: rawptr) -> CTFontRef ---
	CTFontGetXHeight :: proc(font: CTFontRef) -> CGFloat ---
	CTFontGetSize :: proc(font: CTFontRef) -> CGFloat ---
	CTFontCopyPostScriptName :: proc(font: CTFontRef) -> CFStringRef ---
}

@(default_calling_convention = "c")
foreign CoreGraphics {
	CGColorSpaceCreateDeviceGray :: proc() -> CGColorSpaceRef ---
	CGBitmapContextCreate :: proc(data: rawptr, width, height, bitsPerComponent, bytesPerRow: c.size_t, space: CGColorSpaceRef, bitmapInfo: u32) -> CGContextRef ---
	CGContextRelease :: proc(ctx: CGContextRef) ---
	CGContextSetGrayFillColor :: proc(ctx: CGContextRef, gray, alpha: CGFloat) ---
	CGContextScaleCTM :: proc(ctx: CGContextRef, sx, sy: CGFloat) ---
	CGContextSetShouldAntialias :: proc(ctx: CGContextRef, should: bool) ---
	CGContextSetAllowsFontSmoothing :: proc(ctx: CGContextRef, allows: bool) ---
	CGContextSetShouldSmoothFonts :: proc(ctx: CGContextRef, should: bool) ---
	CGContextSetAllowsFontSubpixelPositioning :: proc(ctx: CGContextRef, allows: bool) ---
	CGContextSetShouldSubpixelPositionFonts :: proc(ctx: CGContextRef, should: bool) ---
	CGDataProviderCreateWithData :: proc(info: rawptr, data: rawptr, size: c.size_t, release: rawptr) -> CGDataProviderRef ---
	CGDataProviderRelease :: proc(p: CGDataProviderRef) ---
	CGFontCreateWithDataProvider :: proc(p: CGDataProviderRef) -> CGFontRef ---
}

@(default_calling_convention = "c")
foreign CoreFoundation {
	CFStringCreateWithCharacters :: proc(alloc: rawptr, chars: [^]u16, numChars: int) -> CFStringRef ---
	CFRetain :: proc(cf: rawptr) -> rawptr ---
	CFRelease :: proc(cf: rawptr) ---
}

ATLAS_SIZE :: 2048
GLYPH_PAD :: 1
WHITE :: 4 // a WHITE x WHITE block of full coverage at (0, 0), for solid rectangles

Glyph :: struct {
	u, v, w, h: i32, // atlas rectangle in pixels; w == 0 means nothing to draw
	ox, oy:     i32, // bitmap top-left relative to the pen on the baseline (y down)
	adv:        f32, // advance in device pixels (UI text; code text moves by cell_w)
}

// The fonts zdit draws with (ZDIT_FONTS). .Jetbrains_SF, the default: JetBrains Mono for
// code, built into the binary (app/fonts/LICENSE; nothing is installed), and the macOS
// system UI font (SF Pro) for UI text: names, paths, and labels in the tree and the lists
// (ui_text.odin), which is proportional. .System: SF Mono for all text, on the cell grid
// (the look before JetBrains Mono, and what is used when it cannot be read).
Font_Set :: enum {
	System,
	Jetbrains_SF,
}

FONT_SET_NAMES :: [Font_Set]string {
	.System       = "system",
	.Jetbrains_SF = "jetbrains-sf",
}

DEFAULT_FONT_SET :: Font_Set.Jetbrains_SF

// The font set ZDIT_FONTS asks for: `value` when `set` (an empty value counts as not
// set), else the default. An unknown name gives the default and a warning to print.
font_set_from_env :: proc(value: string, set: bool) -> (fonts: Font_Set, warning: string) {
	if !set || len(value) == 0 {
		return DEFAULT_FONT_SET, ""
	}
	for name, f in FONT_SET_NAMES {
		if value == name {
			return f, ""
		}
	}
	return DEFAULT_FONT_SET, fmt.tprintf("zdit: unknown ZDIT_FONTS %q (jetbrains-sf, the default; system); using %s", value, FONT_SET_NAMES[DEFAULT_FONT_SET])
}

JETBRAINS_MONO_TTF := #load("fonts/JetBrainsMono-Regular.ttf")

// The UI font's em size per point of the font size: 13 pt at the default 15.
UI_FONT_RATIO :: 13.0 / 15.0
// The project badges' font: 9 pt at the default 15 (as the title bar's badge).
BADGE_FONT_RATIO :: 9.0 / 15.0

Glyph_Cache :: struct {
	font:      CTFontRef,
	ui_font:   CTFontRef, // nil: UI text is code text on the cell grid
	fonts:     Font_Set,
	fallbacks: [dynamic]CTFontRef,
	gray:      CGColorSpaceRef,
	scale:     f64,
	size_pt:   f64,
	glyphs:    map[rune]Glyph,
	ui_glyphs: map[rune]Glyph,
	badge_font:   CTFontRef, // the project badges' initials: the system font, small and semibold
	badge_glyphs: map[rune]Glyph,
	atlas:     ^MTL.Texture,
	pack_x:    int,
	pack_y:    int,
	row_h:     int,
	full:      bool,
	// Cell metrics in device pixels.
	cell_w:    int,
	line_h:    int,
	baseline:  int, // from the top of a line; UI text uses it too
	raster_ms: f64,
}

// The system UI font (SF Pro), regular weight.
system_ui_font :: proc(size_pt: f64) -> CTFontRef {
	f := intrinsics.objc_send(rawptr, NSFont, "systemFontOfSize:weight:", NS.Float(size_pt), NS.Float(0))
	return CTFontRef(CFRetain(f))
}

// The system monospaced font (SF Mono).
system_mono_font :: proc(size_pt: f64) -> CTFontRef {
	f := intrinsics.objc_send(rawptr, NSFont, "monospacedSystemFontOfSize:weight:", NS.Float(size_pt), NS.Float(0))
	return CTFontRef(CFRetain(f))
}

// A font from TTF bytes built into the binary (nil if they cannot be read).
embedded_font :: proc(data: []u8, size_pt: f64) -> CTFontRef {
	p := CGDataProviderCreateWithData(nil, raw_data(data), c.size_t(len(data)), nil)
	if p == nil {
		return nil
	}
	g := CGFontCreateWithDataProvider(p)
	CGDataProviderRelease(p)
	if g == nil {
		return nil
	}
	f := CTFontCreateWithGraphicsFont(g, size_pt, nil, nil)
	CFRelease(rawptr(g))
	return f
}

// The PostScript name of `f`, as Core Text reports it.
font_name :: proc(f: CTFontRef, allocator := context.temp_allocator) -> string {
	if f == nil {
		return ""
	}
	s := CTFontCopyPostScriptName(f)
	defer CFRelease(rawptr(s))
	buf: [256]u8
	if !CF.StringGetCString(CF.String(s), &buf[0], len(buf), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8)) {
		return ""
	}
	return strings.clone_from_cstring(cstring(&buf[0]), allocator)
}

// `fonts` defaults to .System here (the cell grid that most headless tests measure); the
// app passes the ZDIT_FONTS choice (font_set_from_env), DEFAULT_FONT_SET when unset.
glyph_cache_init :: proc(gc: ^Glyph_Cache, device: ^MTL.Device, size_pt, scale: f64, fonts := Font_Set.System) {
	gc.size_pt = size_pt
	gc.fonts = .System
	gc.gray = CGColorSpaceCreateDeviceGray()
	// The font size is the glyph box height (ascent + descent), not the em size. This keeps
	// the size of the earlier raylib build, whose font loader used that convention.
	probe := system_mono_font(size_pt)
	em := size_pt * size_pt / (CTFontGetAscent(probe) + CTFontGetDescent(probe))
	CFRelease(rawptr(probe))
	gc.font = system_mono_font(em)
	if fonts == .Jetbrains_SF {
		// JetBrains Mono gets the x-height SF Mono has at this size, so code reads as large
		// as before (the same em would make it 7% smaller). The line height stays.
		if unit := embedded_font(JETBRAINS_MONO_TTF, em); unit != nil {
			code := embedded_font(JETBRAINS_MONO_TTF, em * CTFontGetXHeight(gc.font) / CTFontGetXHeight(unit))
			CFRelease(rawptr(unit))
			CFRelease(rawptr(gc.font))
			gc.font = code
			gc.ui_font = system_ui_font(size_pt * UI_FONT_RATIO)
			gc.fonts = .Jetbrains_SF
		} else {
			fmt.eprintln("zdit: cannot read the built-in JetBrains Mono; using SF Mono for all text (as ZDIT_FONTS=system)")
		}
	}
	bf := intrinsics.objc_send(rawptr, NSFont, "systemFontOfSize:weight:", NS.Float(size_pt * BADGE_FONT_RATIO), NS.Float(0.3))
	gc.badge_font = CTFontRef(CFRetain(bf))
	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.R8Unorm, ATLAS_SIZE, ATLAS_SIZE, false)
	desc->setUsage({.ShaderRead})
	desc->setStorageMode(.Shared)
	gc.atlas = device->newTextureWithDescriptor(desc)
	glyph_cache_set_scale(gc, scale)
}

// Clears the atlas and recomputes metrics for a new backing scale.
glyph_cache_set_scale :: proc(gc: ^Glyph_Cache, scale: f64) {
	gc.scale = scale
	clear(&gc.glyphs)
	clear(&gc.ui_glyphs)
	clear(&gc.badge_glyphs)
	gc.full = false
	white: [WHITE * WHITE]u8
	for &b in white {
		b = 255
	}
	gc.atlas->replaceRegion(MTL.Region{{0, 0, 0}, {WHITE, WHITE, 1}}, 0, &white, WHITE)
	gc.pack_x = WHITE + 1
	gc.pack_y = 0
	gc.row_h = WHITE + 1

	m: [1]u16 = {'M'}
	g: [1]CGGlyph
	adv: [1]CGSize
	CTFontGetGlyphsForCharacters(gc.font, &m[0], &g[0], 1)
	CTFontGetAdvancesForGlyphs(gc.font, 0, &g[0], &adv[0], 1)
	ascent := CTFontGetAscent(gc.font)
	descent := CTFontGetDescent(gc.font)
	gc.cell_w = int(math.round(adv[0].width * scale))
	// Line height: round(size * 1.4) points.
	gc.line_h = int(math.round(math.round(gc.size_pt * 1.4) * scale))
	gc.baseline = int(math.round((f64(gc.line_h) - (ascent + descent) * scale) / 2 + ascent * scale))

	for r in rune(32) ..= 126 {
		glyph_get(gc, r)
		if gc.ui_font != nil {
			ui_glyph(gc, r)
		}
	}
}

glyph_get :: proc(gc: ^Glyph_Cache, r: rune) -> Glyph {
	return lookup(gc, gc.font, &gc.glyphs, r)
}

// A glyph of the badge font (project initials).
badge_glyph :: proc(gc: ^Glyph_Cache, r: rune) -> Glyph {
	return lookup(gc, gc.badge_font, &gc.badge_glyphs, r)
}

// A glyph of the UI font; only when gc.ui_font is set.
ui_glyph :: proc(gc: ^Glyph_Cache, r: rune) -> Glyph {
	return lookup(gc, gc.ui_font, &gc.ui_glyphs, r)
}

@(private = "file")
lookup :: proc(gc: ^Glyph_Cache, font: CTFontRef, glyphs: ^map[rune]Glyph, r: rune) -> Glyph {
	if g, ok := glyphs[r]; ok {
		return g
	}
	g, ok := rasterize(gc, font, r)
	if !ok {
		g = lookup(gc, font, glyphs, '?') if r != '?' else {}
	}
	glyphs[r] = g
	return g
}

// Draws `r` of `font` (or of the font Core Text picks for it, when `font` has none) into
// the atlas. ok is false when no font has it.
@(private = "file")
rasterize :: proc(gc: ^Glyph_Cache, font: CTFontRef, r: rune) -> (Glyph, bool) {
	if r == '\t' {
		return rasterize(gc, font, ' ')
	}
	u: [2]u16
	n := utf16.encode(u[:], {r})
	gl: [2]CGGlyph
	font := font
	if !CTFontGetGlyphsForCharacters(font, &u[0], &gl[0], n) || gl[0] == 0 {
		s := CFStringCreateWithCharacters(nil, &u[0], n)
		fb := CTFontCreateForString(font, s, {0, n})
		CFRelease(rawptr(s))
		if fb == nil || !CTFontGetGlyphsForCharacters(fb, &u[0], &gl[0], n) || gl[0] == 0 {
			return {}, false
		}
		append(&gc.fallbacks, fb)
		font = fb
	}
	s := gc.scale
	advs: [1]CGSize
	CTFontGetAdvancesForGlyphs(font, 0, &gl[0], &advs[0], 1)
	adv := f32(advs[0].width * s)
	if r == ' ' {
		return {adv = adv}, true
	}
	rect: CGRect
	CTFontGetBoundingRectsForGlyphs(font, 0, &gl[0], &rect, 1)
	if rect.size.width <= 0 || rect.size.height <= 0 {
		return {adv = adv}, true
	}
	x0 := int(math.floor(rect.origin.x * s)) - GLYPH_PAD
	y0 := int(math.floor(rect.origin.y * s)) - GLYPH_PAD
	x1 := int(math.ceil((rect.origin.x + rect.size.width) * s)) + GLYPH_PAD
	y1 := int(math.ceil((rect.origin.y + rect.size.height) * s)) + GLYPH_PAD
	w := x1 - x0
	h := y1 - y0
	if gc.pack_x + w > ATLAS_SIZE {
		gc.pack_x = 0
		gc.pack_y += gc.row_h
		gc.row_h = 0
	}
	if gc.pack_y + h > ATLAS_SIZE {
		if !gc.full {
			fmt.eprintln("zdit: glyph atlas is full")
			gc.full = true
		}
		return {adv = adv}, true
	}
	buf := make([]u8, w * h, context.temp_allocator)
	ctx := CGBitmapContextCreate(raw_data(buf), c.size_t(w), c.size_t(h), 8, c.size_t(w), gc.gray, 0)
	CGContextSetShouldAntialias(ctx, true)
	CGContextSetAllowsFontSubpixelPositioning(ctx, false)
	CGContextSetShouldSubpixelPositionFonts(ctx, false)
	CGContextSetGrayFillColor(ctx, 1, 1)
	CGContextScaleCTM(ctx, s, s)
	// The pen sits at pixel (-x0, -y0) from the bitmap's bottom-left corner.
	pos := CGPoint{f64(-x0) / s, f64(-y0) / s}
	CTFontDrawGlyphs(font, &gl[0], &pos, 1, ctx)
	CGContextRelease(ctx)

	gc.atlas->replaceRegion(MTL.Region{{NS.Integer(gc.pack_x), NS.Integer(gc.pack_y), 0}, {NS.Integer(w), NS.Integer(h), 1}}, 0, raw_data(buf), NS.UInteger(w))
	g := Glyph{i32(gc.pack_x), i32(gc.pack_y), i32(w), i32(h), i32(x0), i32(-y1), adv}
	gc.pack_x += w + 1
	gc.row_h = max(gc.row_h, h + 1)
	return g, true
}
