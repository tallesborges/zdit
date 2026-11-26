package main

import "base:runtime"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import stbi "vendor:stb/image"

import nav "../navcore"

// Material file and folder icons (Material Icon Theme for VS Code; sources, licenses,
// and the name mapping: app/material_icons/LICENSE, tools/material_icons/). Each icon is
// built into the binary as a 64 px PNG. The first time an icon is drawn at a size, it is
// decoded and scaled to that size on the CPU (area average) into its cell of a color
// texture, which the shader reads texel for texel. No SVG is read at run time, and only
// the icons on screen are decoded (about 0.2 ms each).

MATERIAL_ICONS_BIN := #load("material_icons/icons.bin")

Material_Key :: struct {
	key:  string,
	icon: u16,
}

Icon_Atlas :: struct {
	tex:  ^MTL.Texture, // RGBA8, a px x px cell per icon in rows of MATERIAL_ICON_COLS
	px:   int,
	have: [MATERIAL_ICON_COUNT]bool, // cells filled at this size
}

// The index of `key` in a table sorted by key, or -1.
@(private = "file")
find_key :: proc(table: []Material_Key, key: string) -> int {
	lo, hi := 0, len(table)
	for lo < hi {
		mid := (lo + hi) / 2
		switch {
		case table[mid].key < key:
			lo = mid + 1
		case table[mid].key > key:
			hi = mid
		case:
			return int(table[mid].icon)
		}
	}
	return -1
}

@(private = "file")
ascii_lower :: proc(s: string, buf: []u8) -> (string, bool) {
	if len(s) > len(buf) {
		return "", false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		buf[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	}
	return string(buf[:len(s)]), true
}

// The icon for a file name: its exact name, then its extensions from the longest
// ("d.ts", then "ts"), then the generic file icon.
material_file_icon :: proc(name: string) -> int {
	buf: [256]u8
	lname, ok := ascii_lower(name, buf[:])
	if !ok {
		return MATERIAL_FILE
	}
	if i := find_key(MATERIAL_BY_NAME[:], lname); i >= 0 {
		return i
	}
	// Each '.' after the first character starts a candidate; ".env" counts as "env".
	for i in 0 ..< len(lname) {
		if lname[i] == '.' && i + 1 < len(lname) {
			if icon := find_key(MATERIAL_BY_EXT[:], lname[i + 1:]); icon >= 0 {
				return icon
			}
		}
	}
	return MATERIAL_FILE
}

// The icon for a folder name, closed or open. As upstream, ".x", "_x", "-x", and
// "__x__" match x.
material_dir_icon :: proc(name: string, open: bool) -> int {
	buf: [256]u8
	lname, ok := ascii_lower(name, buf[:])
	icon := -1
	if ok {
		icon = find_key(MATERIAL_BY_DIR[:], lname)
		if icon < 0 {
			bare := strings.trim_suffix(strings.trim_left(lname, "._-"), "__")
			if len(bare) > 0 && bare != lname {
				icon = find_key(MATERIAL_BY_DIR[:], bare)
			}
		}
	}
	if icon < 0 {
		icon = MATERIAL_FOLDER
	}
	return icon + 1 if open else icon
}

material_node_icon :: proc(n: ^nav.Tree_Node, open: bool) -> int {
	return material_dir_icon(n.name, open) if n.is_dir else material_file_icon(n.name)
}

// The texture for icons of `size` device pixels, with `icon` in its cell. A new size
// makes a new texture; cells are filled as icons are first drawn.
icon_atlas :: proc(r: ^Renderer, size, icon: int) -> ^MTL.Texture {
	a := &r.icons
	px := clamp(size, 1, 4 * MATERIAL_ICON_PX)
	if a.tex == nil || a.px != px {
		rows := (MATERIAL_ICON_COUNT + MATERIAL_ICON_COLS - 1) / MATERIAL_ICON_COLS
		desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, NS.UInteger(MATERIAL_ICON_COLS * px), NS.UInteger(rows * px), false)
		desc->setUsage({.ShaderRead})
		desc->setStorageMode(.Shared)
		tex := r.device->newTextureWithDescriptor(desc)
		if tex == nil {
			return icon_atlas_empty(r)
		}
		if a.tex != nil {
			a.tex->release() // frames in flight keep their own reference
		}
		a.tex = tex
		a.px = px
		a.have = {}
	}
	if icon >= 0 && icon < MATERIAL_ICON_COUNT && !a.have[icon] {
		a.have[icon] = true
		// A cell not drawn before: frames in flight do not read it.
		buf: [4 * MATERIAL_ICON_PX * 4 * MATERIAL_ICON_PX * 4]u8
		cell := buf[:px * px * 4]
		if icon_scaled(icon, px, cell) {
			x, y := (icon % MATERIAL_ICON_COLS) * px, (icon / MATERIAL_ICON_COLS) * px
			a.tex->replaceRegion(MTL.Region{{NS.Integer(x), NS.Integer(y), 0}, {NS.Integer(px), NS.Integer(px), 1}}, 0, raw_data(cell), NS.UInteger(px * 4))
		}
	}
	return a.tex
}

// Icon `icon` decoded and scaled to px x px RGBA in `out`.
icon_scaled :: proc(icon, px: int, out: []u8) -> bool {
	png := MATERIAL_ICONS_BIN[MATERIAL_ICON_OFFSETS[icon]:MATERIAL_ICON_OFFSETS[icon + 1]]
	context.allocator = runtime.heap_allocator()
	w, h, comp: i32
	data := stbi.load_from_memory(raw_data(png), i32(len(png)), &w, &h, &comp, 4)
	if data == nil {
		return false
	}
	defer stbi.image_free(data)
	if w != MATERIAL_ICON_PX || h != MATERIAL_ICON_PX {
		return false
	}
	scale_icon(data[:MATERIAL_ICON_PX * MATERIAL_ICON_PX * 4], px, out)
	return true
}

// A texture to bind before any icon is drawn (the shader needs one).
icon_atlas_empty :: proc(r: ^Renderer) -> ^MTL.Texture {
	if r.icons.tex == nil {
		desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.RGBA8Unorm, 1, 1, false)
		desc->setUsage({.ShaderRead})
		desc->setStorageMode(.Shared)
		r.icons.tex = r.device->newTextureWithDescriptor(desc)
		r.icons.px = 0
	}
	return r.icons.tex
}

// Scales a 64 px RGBA icon to px x px: each output pixel is the area-weighted average
// of the source pixels under it, with colors weighted by alpha, so edges do not darken.
@(private = "file")
scale_icon :: proc(src: []u8, px: int, out: []u8) {
	M :: MATERIAL_ICON_PX
	f := f32(M) / f32(px)
	for oy in 0 ..< px {
		y0, y1 := f32(oy) * f, f32(oy + 1) * f
		for ox in 0 ..< px {
			x0, x1 := f32(ox) * f, f32(ox + 1) * f
			sum: [4]f32
			area: f32
			for sy := int(y0); f32(sy) < y1 && sy < M; sy += 1 {
				wy := min(y1, f32(sy + 1)) - max(y0, f32(sy))
				for sx := int(x0); f32(sx) < x1 && sx < M; sx += 1 {
					wx := min(x1, f32(sx + 1)) - max(x0, f32(sx))
					k := (sy * M + sx) * 4
					wgt := wx * wy
					al := f32(src[k + 3]) * wgt
					sum[0] += f32(src[k]) * al
					sum[1] += f32(src[k + 1]) * al
					sum[2] += f32(src[k + 2]) * al
					sum[3] += al
					area += wgt
				}
			}
			o := (oy * px + ox) * 4
			if sum[3] > 0 {
				out[o] = u8(clamp(sum[0] / sum[3] + 0.5, 0, 255))
				out[o + 1] = u8(clamp(sum[1] / sum[3] + 0.5, 0, 255))
				out[o + 2] = u8(clamp(sum[2] / sum[3] + 0.5, 0, 255))
				out[o + 3] = u8(clamp(sum[3] / area + 0.5, 0, 255))
			} else {
				out[o], out[o + 1], out[o + 2], out[o + 3] = 0, 0, 0, 0
			}
		}
	}
}

// Draws icon `icon` in a px x px box at x, y. `alpha` dims it (ignored paths).
push_icon :: proc(r: ^Renderer, icon, x, y, px: int, alpha: u8 = 255) {
	if icon < 0 || icon >= MATERIAL_ICON_COUNT || px <= 0 {
		return
	}
	icon_atlas(r, px, icon)
	u := f32((icon % MATERIAL_ICON_COLS) * px)
	v := f32((icon / MATERIAL_ICON_COLS) * px)
	append(&r.insts, Inst{pos = {f32(x), f32(y)}, size = {f32(px), f32(px)}, uv = {u, v}, uv_size = {f32(px), f32(px)}, color = {255, 255, 255, alpha}, image = 1})
}
