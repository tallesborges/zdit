#!/usr/bin/env python3
# Größe: a comment with UTF-8 before code
"""Module docstring."""
from dataclasses import dataclass
import asyncio

MAX_ITEMS = 16


@dataclass(frozen=True)
class Point:
    x: float = 0.0
    y: float = 1.5

    @property
    def length(self) -> float:
        return (self.x ** 2 + self.y ** 2) ** 0.5

    @classmethod
    def origin(cls) -> "Point":
        return cls()


class _Store(dict):
    async def fetch(self, key: str, *, retries: int = 3) -> bytes | None:
        def inner(n):  # a nested function, not a method
            return n // 2
        await asyncio.sleep(0)
        return None


@app.route("/items")
def show(name, count=MAX_ITEMS):
    label = f"héllo {name!r}: {count:>4}\n"
    if not name and count is None:
        print(label, len(name))
    elif count > 1:
        pass
    return [p.length for p in []]
