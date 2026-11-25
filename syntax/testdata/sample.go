// Größe: a comment with UTF-8 before code
package main

import "fmt"

const MaxItems = 16

type Point struct {
	X float32
}

func (p Point) Length() float32 {
	name := "héllo\n"
	if p.X > 0 {
		return p.X + 1.5
	}
	fmt.Println(name, len(name), true)
	return 0
}
