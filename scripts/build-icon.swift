#!/usr/bin/swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Original vector artwork; regenerate all macOS icon sizes without external assets.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let assets = root.appendingPathComponent("assets", isDirectory: true)
let iconset = root.appendingPathComponent(".build/Bastion.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func color(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

func png(size: Int) throws -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: size * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.coderInvalidValue)
    }
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: CGFloat(size) / 1024, y: -CGFloat(size) / 1024)
    context.setAllowsAntialiasing(true)

    let tile = CGPath(roundedRect: CGRect(x: 96, y: 88, width: 832, height: 832),
                      cornerWidth: 184, cornerHeight: 184, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: 14), blur: 26, color: color(0x07121E, alpha: 0.30))
    context.addPath(tile)
    context.setFillColor(color(0x10283D))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(tile)
    context.clip()
    let background = CGGradient(colorsSpace: space, colors: [color(0x214C68), color(0x0B1D30)] as CFArray,
                                locations: [0, 1])!
    context.drawLinearGradient(background, start: CGPoint(x: 160, y: 110), end: CGPoint(x: 820, y: 920), options: [])
    let glow = CGGradient(colorsSpace: space, colors: [color(0x75D7E7, alpha: 0.14), color(0x75D7E7, alpha: 0)] as CFArray,
                          locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: 200, y: 130), startRadius: 0,
                               endCenter: CGPoint(x: 200, y: 130), endRadius: 750, options: [])
    context.restoreGState()
    context.addPath(tile)
    context.setStrokeColor(color(0xD8F3FF, alpha: 0.16))
    context.setLineWidth(2)
    context.strokePath()

    let bastion = CGMutablePath()
    bastion.move(to: CGPoint(x: 256, y: 284))
    bastion.addLine(to: CGPoint(x: 360, y: 284))
    bastion.addLine(to: CGPoint(x: 360, y: 368))
    bastion.addLine(to: CGPoint(x: 456, y: 368))
    bastion.addLine(to: CGPoint(x: 456, y: 284))
    bastion.addLine(to: CGPoint(x: 568, y: 284))
    bastion.addLine(to: CGPoint(x: 568, y: 368))
    bastion.addLine(to: CGPoint(x: 664, y: 368))
    bastion.addLine(to: CGPoint(x: 664, y: 284))
    bastion.addLine(to: CGPoint(x: 768, y: 284))
    bastion.addLine(to: CGPoint(x: 768, y: 592))
    bastion.addCurve(to: CGPoint(x: 512, y: 788), control1: CGPoint(x: 768, y: 690), control2: CGPoint(x: 668, y: 754))
    bastion.addCurve(to: CGPoint(x: 256, y: 592), control1: CGPoint(x: 356, y: 754), control2: CGPoint(x: 256, y: 690))
    bastion.closeSubpath()

    let keyhole = CGMutablePath()
    let angle = asin(CGFloat(55) / 61)
    keyhole.addArc(center: CGPoint(x: 512, y: 505), radius: 61,
                   startAngle: .pi - angle, endAngle: angle, clockwise: false)
    keyhole.addLine(to: CGPoint(x: 553, y: 659))
    keyhole.addLine(to: CGPoint(x: 471, y: 659))
    keyhole.closeSubpath()
    let mark = CGMutablePath()
    mark.addPath(bastion)
    mark.addPath(keyhole)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: 10), blur: 15, color: color(0x020D1B, alpha: 0.30))
    context.addPath(mark)
    context.setFillColor(color(0xE4EFF7))
    context.drawPath(using: .eoFill)
    context.restoreGState()
    context.saveGState()
    context.addPath(mark)
    context.clip(using: .evenOdd)
    let silver = CGGradient(colorsSpace: space, colors: [color(0xFCFEFF), color(0xD6E7F2)] as CFArray,
                            locations: [0, 1])!
    context.drawLinearGradient(silver, start: CGPoint(x: 512, y: 284), end: CGPoint(x: 512, y: 788), options: [])
    context.restoreGState()

    guard let image = context.makeImage() else { throw CocoaError(.coderInvalidValue) }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.coderInvalidValue)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    return data as Data
}

for size in [16, 32, 128, 256, 512] {
    try png(size: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"), options: .atomic)
    try png(size: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"), options: .atomic)
}
try png(size: 1024).write(to: assets.appendingPathComponent("Bastion.png"), options: .atomic)
let converter = Process()
converter.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
converter.arguments = ["--convert", "icns", "--output", assets.appendingPathComponent("Bastion.icns").path, iconset.path]
try converter.run()
converter.waitUntilExit()
guard converter.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
print(assets.appendingPathComponent("Bastion.icns").path)
