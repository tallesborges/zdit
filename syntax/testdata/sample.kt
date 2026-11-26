// Größe: a comment with UTF-8 before code
package com.example.demo

import kotlin.math.sqrt

/** A point. */
@JvmInline
data class Point(val x: Double, val y: Double = 1.5) {
    fun length(): Double = sqrt(x * x + y * y)

    companion object {
        const val MAX_ITEMS = 16
        fun origin() = Point(0.0)
    }
}

interface Shape {
    fun area(): Double
}

enum class Direction { NORTH, SOUTH }

object Registry {
    private val names = mutableListOf<String>()
}

sealed class Result<out T>

fun <T> List<T>.second(): T? = getOrNull(1)

suspend fun greet(name: String?, count: Int = 3): String {
    val label = name?.uppercase() ?: "none"
    if (count > 1 && name != null) {
        println("héllo $label: ${count + 1}\n")
    }
    return name!!
}
