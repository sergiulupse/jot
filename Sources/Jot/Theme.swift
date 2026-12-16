//
//  Theme.swift
//  The handful of colours the interface uses. Dark, quiet, out of the way of
//  the footage, with one lavender accent for drawings (a nod to the range bars
//  in review tools) and orange for animation keys.
//

import SwiftUI

enum Theme {
    static let background = Color(red: 0.075, green: 0.075, blue: 0.082)
    static let panel = Color(red: 0.118, green: 0.118, blue: 0.129)
    static let raised = Color(red: 0.165, green: 0.165, blue: 0.180)
    static let stroke = Color.white.opacity(0.08)
    static let accent = Color(red: 0.79, green: 0.71, blue: 0.95)
    static let frameKey = Color(red: 1.00, green: 0.62, blue: 0.30)
    static let note = Color(red: 0.45, green: 0.80, blue: 1.00)
    /// Frozen time on the scrub bar: a freeze note's inserted hold.
    static let frozen = Color(red: 1.00, green: 0.84, blue: 0.20)
    /// Groups on the timeline: a warm red, so they read as containers.
    static let group = Color(red: 0.93, green: 0.36, blue: 0.36)
    static let text = Color.white.opacity(0.92)
    static let secondary = Color.white.opacity(0.55)
}

extension RGBA {
    var color: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    /// From the system colour picker back into something we can save.
    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        self.init(r: Double(ns.redComponent), g: Double(ns.greenComponent),
                  b: Double(ns.blueComponent), a: 1)
    }
}
