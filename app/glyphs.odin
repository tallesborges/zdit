package main

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:math"
import "core:unicode/utf16"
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
}

Glyph_Cache :: struct {
	font:      CTFontRef,
	fallbacks: [dynamic]CTFontRef,
	gray:      CGColorSpaceRef,
	scale:     f64,
	size_pt:   f64,
	glyphs:    map[rune]Glyph,
	atlas:     ^MTL.Texture,
	pack_x:    int,
	pack_y:    int,
	row_h:     int,
	full:      bool,
	// Cell metrics in device pixels.
	cell_w:    int,
	line_h:    int,
	baseline:  int, // from the top of a line
	raster_ms: f64,
}

// The system monospaced font (SF Mono).
system_mono_font :: proc(size_pt: f64) -> CTFontRef {
	f := intrinsics.objc_send(rawptr, NSFont, "monospacedSystemFontOfSize:weight:", NS.Float(size_pt), NS.Float(0))
	return CTFontRef(CFRetain(f))
}

glyph_cache_init :: proc(gc: ^Glyph_Cache, device: ^MTL.Device, size_pt, scale: f64) {
	gc.size_pt = size_pt
	gc.gray = CGColorSpaceCreateDeviceGray()
	// The font size is the glyph box height (ascent + descent), not the em size. This keeps
	// the size of the earlier raylib build, whose font loader used that convention.
	probe := system_mono_font(size_pt)
	em := size_pt * size_pt / (CTFontGetAscent(probe) + CTFontGetDescent(probe))
	CFRelease(rawptr(probe))
	gc.font = system_mono_font(em)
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
	}
}

glyph_get :: proc(gc: ^Glyph_Cache, r: rune) -> Glyph {
	if g, ok := gc.glyphs[r]; ok {
		return g
	}
	g := rasterize(gc, r)
	gc.glyphs[r] = g
	return g
}

@(private = "file")
rasterize :: proc(gc: ^Glyph_Cache, r: rune) -> Glyph {
	if r == ' ' || r == '\t' {
		return {}
	}
	u: [2]u16
	n := utf16.encode(u[:], {r})
	gl: [2]CGGlyph
	font := gc.font
	if !CTFontGetGlyphsForCharacters(font, &u[0], &gl[0], n) || gl[0] == 0 {
		s := CFStringCreateWithCharacters(nil, &u[0], n)
		fb := CTFontCreateForString(gc.font, s, {0, n})
		CFRelease(rawptr(s))
		if fb == nil || !CTFontGetGlyphsForCharacters(fb, &u[0], &gl[0], n) || gl[0] == 0 {
			return glyph_get(gc, '?') if r != '?' else {}
		}
		append(&gc.fallbacks, fb)
		font = fb
	}
	rect: CGRect
	CTFontGetBoundingRectsForGlyphs(font, 0, &gl[0], &rect, 1)
	if rect.size.width <= 0 || rect.size.height <= 0 {
		return {}
	}
	s := gc.scale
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
		return {}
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
	g := Glyph{i32(gc.pack_x), i32(gc.pack_y), i32(w), i32(h), i32(x0), i32(-y1)}
	gc.pack_x += w + 1
	gc.row_h = max(gc.row_h, h + 1)
	return g
}
