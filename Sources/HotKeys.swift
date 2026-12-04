import Carbon.HIToolbox

/// Global shortcuts through Carbon: no Accessibility permission needed.
/// Control + Option + Command + Up / Down / M act on the frontmost app,
/// I toggles the microphone.
@MainActor
enum HotKeys {
    enum Action: UInt32, CaseIterable {
        case louder = 1, quieter, mute, microphone

        var keyCode: Int {
            switch self {
            case .louder: kVK_UpArrow
            case .quieter: kVK_DownArrow
            case .mute: kVK_ANSI_M
            case .microphone: kVK_ANSI_I
            }
        }
    }

    private static var handler: ((Action) -> Void)?

    /// Returns the actions that could not be registered (registration failed).
    @discardableResult
    static func register(_ handle: @escaping (Action) -> Void) -> [Action] {
        guard handler == nil else { return [] }
        handler = handle
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let raw = id.id
            MainActor.assumeIsolated {
                if let action = Action(rawValue: raw) { HotKeys.handler?(action) }
            }
            return noErr
        }, 1, &spec, nil, nil)
        return Action.allCases.filter { action in
            var reference: EventHotKeyRef?
            return RegisterEventHotKey(UInt32(action.keyCode), UInt32(controlKey | optionKey | cmdKey),
                                       EventHotKeyID(signature: 0x6d6f6e6f, id: action.rawValue),
                                       GetApplicationEventTarget(), 0, &reference) != noErr
        }
    }
}
