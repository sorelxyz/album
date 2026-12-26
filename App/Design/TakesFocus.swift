import SwiftUI

extension View {
    /// A field that opens ready to type. SwiftUI of macOS 27 can forget a focus that is set in the first moment of a view, in
    /// `onAppear` and in `task`. So this asks until the field has it.
    /// - Parameters:
    ///   - focus: the focus of the field, or of one inside this view.
    ///   - isReady: the field takes the keys when this turns true.
    ///   - value: it takes them again when this changes.
    func takesFocus(_ focus: FocusState<Bool>.Binding, when isReady: Bool = true, again value: Bool = false) -> some View {
        task(id: [isReady, value]) {
            guard isReady else { return }
            // It can also say "focused" and forget it a moment later.
            var held = 0
            for _ in 0..<20 where held < 3 {
                if focus.wrappedValue { held += 1 } else { (held, focus.wrappedValue) = (0, true) }
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
            }
        }
    }
}
