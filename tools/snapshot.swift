// Renders an HTML file with WKWebView (the engine the app uses) and saves a PNG.
//   swiftc -O tools/snapshot.swift -o /tmp/snapshot -framework Cocoa -framework WebKit
//   /tmp/snapshot page.html out.png [width] [height] [dark]
import Cocoa
import WebKit

let a = CommandLine.arguments
guard a.count >= 3 else { print("usage: snapshot in.html out.png [width] [height] [dark]"); exit(2) }
let width = a.count > 3 ? Double(a[3]) ?? 1100 : 1100
let height = a.count > 4 ? Double(a[4]) ?? 820 : 820
let dark = a.count > 5 && a[5] == "dark"

final class Shot: NSObject, WKNavigationDelegate {
    let web: WKWebView
    let window: NSWindow
    override init() {
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        web = WKWebView(frame: frame)
        super.init()
        window.contentView = web
        web.navigationDelegate = self
        let url = URL(fileURLWithPath: a[1])
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }
    func webView(_ w: WKWebView, didFinish _: WKNavigation!) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let cfg = WKSnapshotConfiguration()
            cfg.afterScreenUpdates = true
            w.takeSnapshot(with: cfg) { img, err in
                guard let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else {
                    print("snapshot failed: \(err.map { "\($0)" } ?? "?")"); exit(1)
                }
                try! png.write(to: URL(fileURLWithPath: a[2]))
                print(a[2]); exit(0)
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let shot = Shot()
app.run()
