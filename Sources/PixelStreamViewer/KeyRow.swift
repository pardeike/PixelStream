#if os(iOS)
import PixelStream
import UIKit

/// The row above the on-screen keyboard: the keys that it lacks. A modifier stays armed for the next key.
final class KeyRow: UIInputView {
    private(set) var armed = Set<UInt16>()
    private let key: (UInt16) -> Void
    private let hide: () -> Void
    private var modifierButtons = [UInt16: UIButton]()

    init(key: @escaping (UInt16) -> Void, hide: @escaping () -> Void) {
        self.key = key
        self.hide = hide
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 4),
                                     stack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4),
                                     stack.topAnchor.constraint(equalTo: topAnchor, constant: 4), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)])
        let keys: [(String, String, UInt16)] = [("esc", "Escape", KeyMap.escape), ("⇥", "Tab", KeyMap.tab), ("⌃", "Control", KeyMap.control), ("⌥", "Option", KeyMap.option),
                                                ("⌘", "Command", KeyMap.command), ("←", "Left", KeyMap.left), ("↓", "Down", KeyMap.down), ("↑", "Up", KeyMap.up), ("→", "Right", KeyMap.right)]
        for (title, name, usage) in keys {
            let isModifier = (KeyMap.control...KeyMap.command).contains(usage)
            let button = button(title: title, name: name) { [weak self] in
                guard let self else { return }
                if isModifier { self.toggle(usage) } else { self.key(usage) }
            }
            if isModifier { modifierButtons[usage] = button }
            stack.addArrangedSubview(button)
        }
        let close = button(title: nil, name: "Hide keyboard") { [weak self] in self?.hide() }
        close.configuration?.image = UIImage(systemName: "keyboard.chevron.compact.down")
        stack.addArrangedSubview(close)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func button(title: String?, name: String, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.title = title
        configuration.baseForegroundColor = .white
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 2, bottom: 8, trailing: 2)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = name
        return button
    }

    private func toggle(_ usage: UInt16) {
        if armed.contains(usage) { armed.remove(usage) } else { armed.insert(usage) }
        show()
    }

    func disarm() {
        guard !armed.isEmpty else { return }
        armed.removeAll()
        show()
    }

    private func show() {
        for (usage, button) in modifierButtons {
            button.configuration?.baseBackgroundColor = armed.contains(usage) ? .white : nil
            button.configuration?.baseForegroundColor = armed.contains(usage) ? .black : .white
        }
    }
}
#endif
