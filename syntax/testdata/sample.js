// Größe: a comment with UTF-8
import { readFile } from "node:fs";

const MAX_ITEMS = 16;
let count = 0;

export class Store extends Base {
  constructor(name) {
    super();
    this.name = name;
  }

  async load(path) {
    const text = await readFile(path, "utf8");
    return JSON.parse(text) ?? null;
  }
}

function greet(who = "world") {
  console.log(`hi ${who}`, /a+b/g, 3.5, true);
}

const view = <Panel title="x">{count}</Panel>;
