// Renders docs/banner.png (1280×640): the README hero and GitHub social preview.
// Usage: swift tools/make-banner.swift docs/icon.png docs/screenshot-dark.png docs/banner.png
import AppKit
import SwiftUI

let args = CommandLine.arguments
let icon = NSImage(contentsOfFile: args[1])!
let shot = NSImage(contentsOfFile: args[2])!

struct Banner: View {
    var body: some View {
        HStack(spacing: 56) {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 18) {
                    Image(nsImage: icon).resizable().frame(width: 112, height: 112)
                    Text("StorageBar+").font(.system(size: 64, weight: .heavy, design: .rounded)).foregroundStyle(.white)
                }
                Text("See what's eating your Mac's disk.")
                    .font(.system(size: 36, weight: .bold)).foregroundStyle(.white)
                Text("Multi-drive menu bar app for developers: internal + external volumes, git worktrees, node_modules, caches, media and System Data, with safe one-click cleanup.")
                    .font(.system(size: 22)).foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    ForEach(["Free & open source", "Native SwiftUI", "macOS 15+ · Apple Silicon"], id: \.self) { t in
                        Text(t).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.white.opacity(0.12), in: Capsule())
                    }
                }
            }
            .frame(width: 640, alignment: .leading)

            Image(nsImage: shot).resizable().scaledToFill()
                .frame(width: 400, height: 560, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.15), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.5), radius: 30, y: 16)
        }
        .padding(.horizontal, 64)
        .frame(width: 1280, height: 640)
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.13, blue: 0.32), Color(red: 0.04, green: 0.04, blue: 0.09)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }
}

MainActor.assumeIsolated {
    let renderer = ImageRenderer(content: Banner())
    renderer.scale = 1
    guard let img = renderer.nsImage, let tiff = img.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { exit(1) }
    try? png.write(to: URL(fileURLWithPath: args[3]))
}
