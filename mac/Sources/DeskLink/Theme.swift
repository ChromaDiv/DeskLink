import AppKit
import SwiftUI

/// DeskLink's colours: ember is the one accent, on the graphite and glass all MyMacLab apps share.
enum Brand {
    static let ember = Color(red: 0xFF / 255, green: 0x7A / 255, blue: 0x45 / 255)
    static let onEmber = Color(red: 0x2B / 255, green: 0x0E / 255, blue: 0x03 / 255) // text on ember
    static let graphite = Color(red: 0x22 / 255, green: 0x25 / 255, blue: 0x2C / 255)
}

/// View-local state without the @State macro (not available with Command Line Tools only).
@propertyWrapper struct Local<Value>: DynamicProperty {
    final class Box: ObservableObject { @Published var value: Value; init(_ v: Value) { value = v } }
    @StateObject private var box: Box
    init(wrappedValue: @autoclosure @escaping () -> Value) { _box = StateObject(wrappedValue: Box(wrappedValue())) }
    var wrappedValue: Value { get { box.value } nonmutating set { box.value = newValue } }
    var projectedValue: Binding<Value> { Binding(get: { box.value }, set: { box.value = $0 }) }
}

/// Liquid Glass on macOS 26 and later; frosted material before.
extension View {
    @ViewBuilder func glass(_ radius: CGFloat, interactive: Bool = false) -> some View {
        if #available(macOS 26, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: .rect(cornerRadius: radius))
        } else {
            background(.regularMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }

    @ViewBuilder func glassButton() -> some View {
        if #available(macOS 26, *) { buttonStyle(.glass) } else { buttonStyle(.bordered) }
    }
}

/// The one main action on a screen.
struct EmberButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(Brand.onEmber)
            .padding(.horizontal, 16).padding(.vertical, 7)
            .background(Brand.ember, in: Capsule())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.75 : 1)
    }
}

/// The soft ember glow behind a glass window's header.
struct EmberGlow: View {
    var body: some View {
        Circle().fill(Brand.ember).frame(width: 340).offset(x: -110, y: -190)
            .blur(radius: 90).opacity(0.2).allowsHitTesting(false)
    }
}

/// A translucent window with no title strip, movable by its background.
func glassWindow<Content: View>(title: String, size: NSSize, content: Content) -> NSWindow {
    let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    w.title = title
    w.titlebarAppearsTransparent = true
    w.titleVisibility = .hidden
    w.isMovableByWindowBackground = true
    w.isOpaque = false
    w.backgroundColor = .clear
    w.isReleasedWhenClosed = false
    w.minSize = NSSize(width: 640, height: 460)
    w.appearance = NSAppearance(named: .darkAqua) // space black, like mymaclab.com, whatever is behind the window
    let glass = NSVisualEffectView()
    glass.material = .hudWindow
    glass.blendingMode = .behindWindow
    glass.state = .active
    let host = NSHostingView(rootView: content.background(Color(red: 0x12 / 255, green: 0x14 / 255, blue: 0x17 / 255).opacity(0.78).ignoresSafeArea()))
    host.sizingOptions = []
    host.frame = glass.bounds
    host.autoresizingMask = [.width, .height]
    glass.addSubview(host)
    w.contentView = glass
    w.center()
    return w
}
