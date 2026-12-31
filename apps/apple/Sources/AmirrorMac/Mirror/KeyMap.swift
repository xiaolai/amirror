import AppKit
import Carbon.HIToolbox
import Foundation

/// Clean-room ANSI/ISO Darwin `NSEvent.keyCode` mapping to USB HID Boot Keyboard usage codes
/// (for UHID 6KRO mode) and Android `AKEYCODE_*` constants (for SDK `INJECT_KEYCODE` fallback).
/// Never forwards raw Darwin scan codes as Android keycodes.
public enum KeyMap {
    public struct KeyEntry: Equatable, Sendable {
        public let hidUsage: UInt8
        public let androidKeyCode: Int32
    }

    public static let table: [UInt16: KeyEntry] = [
        UInt16(kVK_ANSI_A): KeyEntry(hidUsage: 0x04, androidKeyCode: 29),
        UInt16(kVK_ANSI_B): KeyEntry(hidUsage: 0x05, androidKeyCode: 30),
        UInt16(kVK_ANSI_C): KeyEntry(hidUsage: 0x06, androidKeyCode: 31),
        UInt16(kVK_ANSI_D): KeyEntry(hidUsage: 0x07, androidKeyCode: 32),
        UInt16(kVK_ANSI_E): KeyEntry(hidUsage: 0x08, androidKeyCode: 33),
        UInt16(kVK_ANSI_F): KeyEntry(hidUsage: 0x09, androidKeyCode: 34),
        UInt16(kVK_ANSI_G): KeyEntry(hidUsage: 0x0A, androidKeyCode: 35),
        UInt16(kVK_ANSI_H): KeyEntry(hidUsage: 0x0B, androidKeyCode: 36),
        UInt16(kVK_ANSI_I): KeyEntry(hidUsage: 0x0C, androidKeyCode: 37),
        UInt16(kVK_ANSI_J): KeyEntry(hidUsage: 0x0D, androidKeyCode: 38),
        UInt16(kVK_ANSI_K): KeyEntry(hidUsage: 0x0E, androidKeyCode: 39),
        UInt16(kVK_ANSI_L): KeyEntry(hidUsage: 0x0F, androidKeyCode: 40),
        UInt16(kVK_ANSI_M): KeyEntry(hidUsage: 0x10, androidKeyCode: 41),
        UInt16(kVK_ANSI_N): KeyEntry(hidUsage: 0x11, androidKeyCode: 42),
        UInt16(kVK_ANSI_O): KeyEntry(hidUsage: 0x12, androidKeyCode: 43),
        UInt16(kVK_ANSI_P): KeyEntry(hidUsage: 0x13, androidKeyCode: 44),
        UInt16(kVK_ANSI_Q): KeyEntry(hidUsage: 0x14, androidKeyCode: 45),
        UInt16(kVK_ANSI_R): KeyEntry(hidUsage: 0x15, androidKeyCode: 46),
        UInt16(kVK_ANSI_S): KeyEntry(hidUsage: 0x16, androidKeyCode: 47),
        UInt16(kVK_ANSI_T): KeyEntry(hidUsage: 0x17, androidKeyCode: 48),
        UInt16(kVK_ANSI_U): KeyEntry(hidUsage: 0x18, androidKeyCode: 49),
        UInt16(kVK_ANSI_V): KeyEntry(hidUsage: 0x19, androidKeyCode: 50),
        UInt16(kVK_ANSI_W): KeyEntry(hidUsage: 0x1A, androidKeyCode: 51),
        UInt16(kVK_ANSI_X): KeyEntry(hidUsage: 0x1B, androidKeyCode: 52),
        UInt16(kVK_ANSI_Y): KeyEntry(hidUsage: 0x1C, androidKeyCode: 53),
        UInt16(kVK_ANSI_Z): KeyEntry(hidUsage: 0x1D, androidKeyCode: 54),
        UInt16(kVK_ANSI_1): KeyEntry(hidUsage: 0x1E, androidKeyCode: 8),
        UInt16(kVK_ANSI_2): KeyEntry(hidUsage: 0x1F, androidKeyCode: 9),
        UInt16(kVK_ANSI_3): KeyEntry(hidUsage: 0x20, androidKeyCode: 10),
        UInt16(kVK_ANSI_4): KeyEntry(hidUsage: 0x21, androidKeyCode: 11),
        UInt16(kVK_ANSI_5): KeyEntry(hidUsage: 0x22, androidKeyCode: 12),
        UInt16(kVK_ANSI_6): KeyEntry(hidUsage: 0x23, androidKeyCode: 13),
        UInt16(kVK_ANSI_7): KeyEntry(hidUsage: 0x24, androidKeyCode: 14),
        UInt16(kVK_ANSI_8): KeyEntry(hidUsage: 0x25, androidKeyCode: 15),
        UInt16(kVK_ANSI_9): KeyEntry(hidUsage: 0x26, androidKeyCode: 16),
        UInt16(kVK_ANSI_0): KeyEntry(hidUsage: 0x27, androidKeyCode: 7),
        UInt16(kVK_Return): KeyEntry(hidUsage: 0x28, androidKeyCode: 66),
        UInt16(kVK_ANSI_KeypadEnter): KeyEntry(hidUsage: 0x58, androidKeyCode: 160),
        UInt16(kVK_ANSI_Keypad0): KeyEntry(hidUsage: 0x62, androidKeyCode: 144),
        UInt16(kVK_ANSI_Keypad1): KeyEntry(hidUsage: 0x59, androidKeyCode: 145),
        UInt16(kVK_ANSI_Keypad2): KeyEntry(hidUsage: 0x5A, androidKeyCode: 146),
        UInt16(kVK_ANSI_Keypad3): KeyEntry(hidUsage: 0x5B, androidKeyCode: 147),
        UInt16(kVK_ANSI_Keypad4): KeyEntry(hidUsage: 0x5C, androidKeyCode: 148),
        UInt16(kVK_ANSI_Keypad5): KeyEntry(hidUsage: 0x5D, androidKeyCode: 149),
        UInt16(kVK_ANSI_Keypad6): KeyEntry(hidUsage: 0x5E, androidKeyCode: 150),
        UInt16(kVK_ANSI_Keypad7): KeyEntry(hidUsage: 0x5F, androidKeyCode: 151),
        UInt16(kVK_ANSI_Keypad8): KeyEntry(hidUsage: 0x60, androidKeyCode: 152),
        UInt16(kVK_ANSI_Keypad9): KeyEntry(hidUsage: 0x61, androidKeyCode: 153),
        UInt16(kVK_Escape): KeyEntry(hidUsage: 0x29, androidKeyCode: 111),
        UInt16(kVK_Delete): KeyEntry(hidUsage: 0x2A, androidKeyCode: 67),
        UInt16(kVK_Tab): KeyEntry(hidUsage: 0x2B, androidKeyCode: 61),
        UInt16(kVK_Space): KeyEntry(hidUsage: 0x2C, androidKeyCode: 62),
        UInt16(kVK_ANSI_Minus): KeyEntry(hidUsage: 0x2D, androidKeyCode: 69),
        UInt16(kVK_ANSI_Equal): KeyEntry(hidUsage: 0x2E, androidKeyCode: 70),
        UInt16(kVK_ANSI_LeftBracket): KeyEntry(hidUsage: 0x2F, androidKeyCode: 71),
        UInt16(kVK_ANSI_RightBracket): KeyEntry(hidUsage: 0x30, androidKeyCode: 72),
        UInt16(kVK_ANSI_Backslash): KeyEntry(hidUsage: 0x31, androidKeyCode: 73),
        UInt16(kVK_ANSI_Semicolon): KeyEntry(hidUsage: 0x33, androidKeyCode: 74),
        UInt16(kVK_ANSI_Quote): KeyEntry(hidUsage: 0x34, androidKeyCode: 75),
        UInt16(kVK_ANSI_Grave): KeyEntry(hidUsage: 0x35, androidKeyCode: 68),
        UInt16(kVK_ANSI_Comma): KeyEntry(hidUsage: 0x36, androidKeyCode: 55),
        UInt16(kVK_ANSI_Period): KeyEntry(hidUsage: 0x37, androidKeyCode: 56),
        UInt16(kVK_ANSI_Slash): KeyEntry(hidUsage: 0x38, androidKeyCode: 76),
        UInt16(kVK_CapsLock): KeyEntry(hidUsage: 0x39, androidKeyCode: 115),
        UInt16(kVK_F1): KeyEntry(hidUsage: 0x3A, androidKeyCode: 131),
        UInt16(kVK_F2): KeyEntry(hidUsage: 0x3B, androidKeyCode: 132),
        UInt16(kVK_F3): KeyEntry(hidUsage: 0x3C, androidKeyCode: 133),
        UInt16(kVK_F4): KeyEntry(hidUsage: 0x3D, androidKeyCode: 134),
        UInt16(kVK_F5): KeyEntry(hidUsage: 0x3E, androidKeyCode: 135),
        UInt16(kVK_F6): KeyEntry(hidUsage: 0x3F, androidKeyCode: 136),
        UInt16(kVK_F7): KeyEntry(hidUsage: 0x40, androidKeyCode: 137),
        UInt16(kVK_F8): KeyEntry(hidUsage: 0x41, androidKeyCode: 138),
        UInt16(kVK_F9): KeyEntry(hidUsage: 0x42, androidKeyCode: 139),
        UInt16(kVK_F10): KeyEntry(hidUsage: 0x43, androidKeyCode: 140),
        UInt16(kVK_F11): KeyEntry(hidUsage: 0x44, androidKeyCode: 141),
        UInt16(kVK_F12): KeyEntry(hidUsage: 0x45, androidKeyCode: 142),
        UInt16(kVK_Home): KeyEntry(hidUsage: 0x4A, androidKeyCode: 122),
        UInt16(kVK_PageUp): KeyEntry(hidUsage: 0x4B, androidKeyCode: 92),
        UInt16(kVK_ForwardDelete): KeyEntry(hidUsage: 0x4C, androidKeyCode: 112),
        UInt16(kVK_End): KeyEntry(hidUsage: 0x4D, androidKeyCode: 123),
        UInt16(kVK_PageDown): KeyEntry(hidUsage: 0x4E, androidKeyCode: 93),
        UInt16(kVK_RightArrow): KeyEntry(hidUsage: 0x4F, androidKeyCode: 22),
        UInt16(kVK_LeftArrow): KeyEntry(hidUsage: 0x50, androidKeyCode: 21),
        UInt16(kVK_DownArrow): KeyEntry(hidUsage: 0x51, androidKeyCode: 20),
        UInt16(kVK_UpArrow): KeyEntry(hidUsage: 0x52, androidKeyCode: 19),
        UInt16(kVK_ISO_Section): KeyEntry(hidUsage: 0x64, androidKeyCode: 73),
    ]

    public static let capsLockMacKeyCode = UInt16(kVK_CapsLock)
    public static let capsLockHidUsage: UInt8 = 0x39
    public static let capsLockAndroidKeyCode: Int32 = 115

    public static func hidUsage(forMacKeyCode keyCode: UInt16) -> UInt8? {
        table[keyCode]?.hidUsage
    }

    public static func androidKeyCode(forMacKeyCode keyCode: UInt16) -> Int32? {
        table[keyCode]?.androidKeyCode
    }

    public static func isSpecialNavigationOrControlKey(_ keyCode: UInt16) -> Bool {
        switch Int(keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Escape, kVK_Delete, kVK_ForwardDelete, kVK_Tab,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
             kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
             kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12:
            return true
        default:
            return false
        }
    }

    /// USB HID Boot Keyboard modifier bitmap (`bit0=LCtrl, bit1=LShift, bit2=LAlt, bit3=LGui`).
    public static func hidModifierMask(from flags: NSEvent.ModifierFlags, mapCommandToControl: Bool = true) -> UInt8 {
        var mask: UInt8 = 0
        if flags.contains(.control) || (mapCommandToControl && flags.contains(.command)) {
            mask |= 0x01
        }
        if flags.contains(.shift) {
            mask |= 0x02
        }
        if flags.contains(.option) {
            mask |= 0x04
        }
        if !mapCommandToControl && flags.contains(.command) {
            mask |= 0x08
        }
        return mask
    }

    /// Android `KeyEvent.META_*` flags (`SHIFT_ON|SHIFT_LEFT_ON=0x41, ALT_ON|ALT_LEFT_ON=0x12, CTRL_ON|CTRL_LEFT_ON=0x3000`).
    public static func androidMetaState(from flags: NSEvent.ModifierFlags, mapCommandToControl: Bool = true) -> Int32 {
        var meta: Int32 = 0
        if flags.contains(.shift) {
            meta |= 0x01 | 0x40 // AMETA_SHIFT_ON | AMETA_SHIFT_LEFT_ON
        }
        if flags.contains(.option) {
            meta |= 0x02 | 0x10 // AMETA_ALT_ON | AMETA_ALT_LEFT_ON
        }
        if flags.contains(.control) || (mapCommandToControl && flags.contains(.command)) {
            meta |= 0x1000 | 0x2000 // AMETA_CTRL_ON | AMETA_CTRL_LEFT_ON
        }
        return meta
    }
}

/// 8-byte USB HID Boot Keyboard 6KRO input report state.
public struct HidKeyboardState: Sendable, Equatable {
    public var modifiers: UInt8 = 0
    public var keys: [UInt8] = [0, 0, 0, 0, 0, 0]

    public init() {}

    public mutating func press(_ hidUsage: UInt8) {
        if keys.contains(hidUsage) { return }
        if let idx = keys.firstIndex(of: 0) {
            keys[idx] = hidUsage
        }
    }

    public mutating func release(_ hidUsage: UInt8) {
        for idx in keys.indices where keys[idx] == hidUsage {
            keys[idx] = 0
        }
    }

    public mutating func clear() {
        modifiers = 0
        keys = [0, 0, 0, 0, 0, 0]
    }

    public func toReportBytes() -> [UInt8] {
        [modifiers, 0, keys[0], keys[1], keys[2], keys[3], keys[4], keys[5]]
    }
}
