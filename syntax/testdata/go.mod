// A generic module file for tests.
module example.com/demo

go 1.22

toolchain go1.22.4

require (
	example.com/lib v1.2.3
	example.org/other v0.4.0 // indirect
)

replace example.com/lib => ../lib

exclude example.com/old v0.1.0

retract v1.0.1
