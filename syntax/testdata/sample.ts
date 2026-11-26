// Größe: a comment with UTF-8
import type { Config } from "./config";

export interface Point {
  readonly x: number;
  label?: string;
}

type Id = string | number;

enum Mode { On, Off }

export function area<T extends Point>(p: T, scale: number = 2): number {
  const name: string = "héllo";
  return p.x * scale;
}

abstract class Shape implements Point {
  x = 1;
  private cache: Map<Id, boolean> = new Map();
}
