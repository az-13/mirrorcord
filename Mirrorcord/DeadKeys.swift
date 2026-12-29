import AppKit
import Carbon.HIToolbox

/// Accents typed in two steps: a dead key, which shows nothing by itself, then the letter it goes on (⌥E then E for é
/// on a US or UK keyboard, ^ then E for ê on a French one). Works out what the pair makes, with the Mac's current
/// keyboard layout.
struct DeadKeys {
    private var state: UInt32 = 0
    /// An accent is waiting for its letter. (The upper half of the state isn't about waiting.)
    var isPending: Bool { state & 0xFFFF != 0 }

    mutating func clear() { state = 0 }

    /// What this key adds to the text: "" for the accent key itself, then "é" for its letter ("´x" where the two don't
    /// combine). nil when no accent is involved: type the key as usual.
    /// `characters`: the event's own, empty for a dead key. `layout`: the keyboard layout's data.
    mutating func type(keyCode: UInt16, characters: String, modifiers: NSEvent.ModifierFlags, isRepeat: Bool = false,
                       layout: Data? = DeadKeys.currentLayout) -> String? {
        guard isPending || characters.isEmpty else { return nil }
        if characters.isEmpty, isRepeat { return "" }   // an accent key held down is still one accent
        guard let layout else { clear(); return nil }
        var pressed: UInt32 = 0
        for (flag, carbon) in [(NSEvent.ModifierFlags.shift, shiftKey), (.capsLock, alphaLock), (.option, optionKey)]
        where modifiers.contains(flag) { pressed |= UInt32(carbon >> 8) }
        var length = 0
        var typed = [UniChar](repeating: 0, count: 8)
        let status = layout.withUnsafeBytes { raw -> OSStatus in
            guard let table = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return OSStatus(paramErr) }
            return UCKeyTranslate(table, keyCode, UInt16(kUCKeyActionDown), pressed, UInt32(LMGetKbdType()), 0, &state,
                                  typed.count, &length, &typed)
        }
        guard status == noErr else { clear(); return nil }
        if !isPending { clear() }
        return String(utf16CodeUnits: typed, count: length)
    }

    /// Ends the wait without a letter, the way macOS does when Return, a click or a shortcut comes next: what the accent
    /// is by itself ("´"), or on some layouts the letter it was (Vietnamese). "" when nothing waits.
    mutating func finish(layout: Data? = DeadKeys.currentLayout) -> String {
        guard isPending else { return "" }
        // Return gives the waiting text and a line break; Space would add a space on some layouts.
        let text = type(keyCode: UInt16(kVK_Return), characters: "\r", modifiers: [], layout: layout) ?? ""
        clear()
        return String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    }

    /// The layout in use now (behind a Chinese or Japanese input method, the one it builds on). Main thread only.
    static var currentLayout: Data? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(data).takeUnretainedValue() as Data
    }
}
