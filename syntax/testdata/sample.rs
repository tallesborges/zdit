// Größe: a comment with UTF-8 before code
use std::collections::HashMap;

/// Documentation comment.
#[derive(Debug)]
pub struct Point {
    x: f32,
}

const MAX_ITEMS: usize = 16;

fn main() {
    let name = "héllo\n";
    let mut map: HashMap<String, i32> = HashMap::new();
    if map.is_empty() {
        println!("{} {}", name, 1.5);
    }
    let _v = Some(true);
}
