// Größe: a comment with UTF-8 before code
package com.example.demo;

import java.util.List;
import java.util.Map;

/** A point. */
@SuppressWarnings("unchecked")
public final class Point<T extends Comparable<T>> implements Shape {
    public static final int MAX_ITEMS = 16;
    private final double x;

    public Point(double x) {
        this.x = x;
    }

    @Override
    public double area() {
        return x * 1.5;
    }

    public <K> Map<K, List<T>> group(List<T> items, int limit) throws Exception {
        String label = "héllo\n";
        if (items == null || limit > MAX_ITEMS) {
            return null;
        }
        System.out.println(label + items.size());
        return Map.of();
    }

    static class Inner {}
}

interface Shape {
    double area();
}

enum Direction { NORTH, SOUTH }

record Pair<A, B>(A first, B second) {}
