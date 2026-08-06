#!/usr/bin/swift

import AppKit
import Foundation

private let canvasSize = NSSize(width: 760, height: 480)

private func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(
        calibratedRed: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

private func roundedRect(_ rect: NSRect, radius: CGFloat, fill: NSColor, stroke: NSColor? = nil) {
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    fill.setFill()
    path.fill()
    if let stroke {
        stroke.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

private func centeredText(
    _ text: String,
    in rect: NSRect,
    font: NSFont,
    foreground: NSColor,
    kern: CGFloat = 0
) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineBreakMode = .byTruncatingTail
    (text as NSString).draw(
        in: rect,
        withAttributes: [
            .font: font,
            .foregroundColor: foreground,
            .paragraphStyle: paragraph,
            .kern: kern,
        ]
    )
}

private func drawGlow(in rect: NSRect, tint: NSColor) {
    guard let gradient = NSGradient(colorsAndLocations:
        (tint.withAlphaComponent(0.30), 0),
        (tint.withAlphaComponent(0.10), 0.45),
        (tint.withAlphaComponent(0), 1)
    ) else { return }
    gradient.draw(in: NSBezierPath(ovalIn: rect), relativeCenterPosition: .zero)
}

private func drawArrow() {
    let glow = NSBezierPath()
    glow.move(to: NSPoint(x: 330, y: 288))
    glow.line(to: NSPoint(x: 427, y: 288))
    glow.lineCapStyle = .round
    glow.lineWidth = 11
    color(0x4ADDCF, alpha: 0.18).setStroke()
    glow.stroke()

    let line = NSBezierPath()
    line.move(to: NSPoint(x: 330, y: 288))
    line.line(to: NSPoint(x: 424, y: 288))
    line.lineCapStyle = .round
    line.lineWidth = 3
    color(0x8EF3EA, alpha: 0.90).setStroke()
    line.stroke()

    let arrowHead = NSBezierPath()
    arrowHead.move(to: NSPoint(x: 412, y: 276))
    arrowHead.line(to: NSPoint(x: 427, y: 288))
    arrowHead.line(to: NSPoint(x: 412, y: 300))
    arrowHead.lineCapStyle = .round
    arrowHead.lineJoinStyle = .round
    arrowHead.lineWidth = 3
    color(0xFFB36B).setStroke()
    arrowHead.stroke()
}

guard CommandLine.arguments.count == 2 else {
    fputs("사용법: GenerateDMGBackground.swift <출력 PNG>\n", stderr)
    exit(2)
}

let image = NSImage(size: canvasSize)
image.lockFocusFlipped(true)

let canvas = NSRect(origin: .zero, size: canvasSize)
NSGraphicsContext.current?.imageInterpolation = .high

let background = NSGradient(colorsAndLocations:
    (color(0x071725), 0),
    (color(0x0A2538), 0.55),
    (color(0x081C2D), 1)
)
background?.draw(in: canvas, angle: -18)

drawGlow(in: NSRect(x: -145, y: 70, width: 480, height: 480), tint: color(0x1BCFC8))
drawGlow(in: NSRect(x: 430, y: -100, width: 480, height: 480), tint: color(0xFF643C))

// A very subtle market grid keeps the background from feeling flat without
// competing with Finder's large application icons.
color(0xA8D8E8, alpha: 0.045).setStroke()
for x in stride(from: CGFloat(20), through: canvasSize.width, by: 40) {
    let line = NSBezierPath()
    line.move(to: NSPoint(x: x, y: 0))
    line.line(to: NSPoint(x: x, y: canvasSize.height))
    line.lineWidth = 0.5
    line.stroke()
}
for y in stride(from: CGFloat(0), through: canvasSize.height, by: 40) {
    let line = NSBezierPath()
    line.move(to: NSPoint(x: 0, y: y))
    line.line(to: NSPoint(x: canvasSize.width, y: y))
    line.lineWidth = 0.5
    line.stroke()
}

roundedRect(
    NSRect(x: 58, y: 176, width: 250, height: 222),
    radius: 26,
    fill: color(0x06141F, alpha: 0.36),
    stroke: color(0x7EF5EA, alpha: 0.17)
)
roundedRect(
    NSRect(x: 452, y: 176, width: 250, height: 222),
    radius: 26,
    fill: color(0x06141F, alpha: 0.36),
    stroke: color(0xFFB06B, alpha: 0.17)
)

// Finder chooses the label color independently from a picture background.
// These light shelves keep both labels readable in Light and Dark appearance.
roundedRect(
    NSRect(x: 82, y: 366, width: 202, height: 31),
    radius: 12,
    fill: color(0xEAF8FB, alpha: 0.86),
    stroke: color(0xFFFFFF, alpha: 0.28)
)
roundedRect(
    NSRect(x: 476, y: 366, width: 202, height: 31),
    radius: 12,
    fill: color(0xFFF3E8, alpha: 0.86),
    stroke: color(0xFFFFFF, alpha: 0.28)
)

roundedRect(
    NSRect(x: 303, y: 198, width: 154, height: 32),
    radius: 16,
    fill: color(0xFFFFFF, alpha: 0.075),
    stroke: color(0xFFFFFF, alpha: 0.09)
)
centeredText(
    "끌어서 설치",
    in: NSRect(x: 303, y: 205, width: 154, height: 20),
    font: .systemFont(ofSize: 12, weight: .semibold),
    foreground: color(0xEAFBFF, alpha: 0.92),
    kern: 0.2
)
drawArrow()

centeredText(
    "MARKET TEMPERATURE",
    in: NSRect(x: 80, y: 35, width: 600, height: 18),
    font: .systemFont(ofSize: 11, weight: .bold),
    foreground: color(0x69E8DF, alpha: 0.86),
    kern: 2.3
)
centeredText(
    "시장체온을 설치하세요",
    in: NSRect(x: 80, y: 62, width: 600, height: 40),
    font: .systemFont(ofSize: 28, weight: .bold),
    foreground: color(0xF5FCFF)
)
centeredText(
    "왼쪽 앱을 오른쪽 응용 프로그램 폴더로 옮기면 설치가 끝납니다.",
    in: NSRect(x: 80, y: 110, width: 600, height: 24),
    font: .systemFont(ofSize: 14, weight: .medium),
    foreground: color(0xD3E9F1, alpha: 0.80)
)

roundedRect(
    NSRect(x: 252, y: 435, width: 256, height: 26),
    radius: 13,
    fill: color(0x000000, alpha: 0.20)
)
centeredText(
    "macOS 14 이상  ·  Apple Silicon",
    in: NSRect(x: 252, y: 441, width: 256, height: 16),
    font: .systemFont(ofSize: 10.5, weight: .medium),
    foreground: color(0xCEE8F0, alpha: 0.68),
    kern: 0.1
)

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:]) else {
    fputs("설치 배경 이미지를 만들지 못했습니다.\n", stderr)
    exit(1)
}

do {
    try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
} catch {
    fputs("설치 배경 이미지를 저장하지 못했습니다: \(error)\n", stderr)
    exit(1)
}
