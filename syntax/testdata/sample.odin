package demo

import "core:fmt"

// Größe: a comment with UTF-8 before code
MAX_ITEMS :: 16

Point :: struct {
	x, y: f32,
}

@(private)
length :: proc(p: Point) -> f32 {
	name := "héllo\n"
	if p.x > 0 {
		return p.x + 1.5
	}
	fmt.println(name, true)
	return 0
}
