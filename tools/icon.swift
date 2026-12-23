import AppKit
let s: CGFloat = 1024
let img = NSImage(size: NSSize(width: s, height: s))
img.lockFocus()
let r = NSRect(x: 80, y: 80, width: 864, height: 864)
let p = NSBezierPath(roundedRect: r, xRadius: 190, yRadius: 190)
NSGradient(starting: NSColor(red: 0.13, green: 0.55, blue: 1, alpha: 1), ending: NSColor(red: 0.2, green: 0.85, blue: 0.55, alpha: 1))!.draw(in: p, angle: -45)
let cfg = NSImage.SymbolConfiguration(pointSize: 520, weight: .bold).applying(.init(paletteColors: [.white]))
if let sym = NSImage(systemSymbolName: "arrow.down.to.line", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
  let sz = sym.size; sym.draw(in: NSRect(x: (s-sz.width)/2, y: (s-sz.height)/2, width: sz.width, height: sz.height))
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
