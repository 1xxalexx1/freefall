import Foundation

/// Key-name -> macOS virtual key code (ANSI layout) and modifier parsing.
public enum KeyMap {
    public struct Modifier: Sendable, Equatable {
        public let flag: KeyModifiers
        public let keyCode: UInt16
    }

    public static let modifiers: [String: Modifier] = {
        let cmd = Modifier(flag: .command, keyCode: 55)
        let shift = Modifier(flag: .shift, keyCode: 56)
        let opt = Modifier(flag: .option, keyCode: 58)
        let ctrl = Modifier(flag: .control, keyCode: 59)
        let fn = Modifier(flag: .function, keyCode: 63)
        return ["cmd": cmd, "command": cmd, "meta": cmd, "super": cmd,
                "shift": shift,
                "opt": opt, "option": opt, "alt": opt,
                "ctrl": ctrl, "control": ctrl,
                "fn": fn, "function": fn]
    }()

    public static let keyCodes: [String: UInt16] = {
        var m: [String: UInt16] = [:]
        let letters: [(String, UInt16)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9),
            ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("o", 31), ("u", 32),
            ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("k", 40), ("n", 45), ("m", 46)]
        for (k, v) in letters { m[k] = v }
        let digits: [(String, UInt16)] = [("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("6", 22),
                                          ("7", 26), ("8", 28), ("9", 25), ("0", 29)]
        for (k, v) in digits { m[k] = v }
        let punct: [(String, UInt16)] = [
            ("=", 24), ("equal", 24), ("equals", 24), ("-", 27), ("minus", 27), ("]", 30), ("rightbracket", 30),
            ("[", 33), ("leftbracket", 33), ("'", 39), ("quote", 39), (";", 41), ("semicolon", 41),
            ("\\", 42), ("backslash", 42), (",", 43), ("comma", 43), ("/", 44), ("slash", 44),
            (".", 47), ("period", 47), ("dot", 47), ("`", 50), ("grave", 50), ("backtick", 50)]
        for (k, v) in punct { m[k] = v }
        let named: [(String, UInt16)] = [
            ("return", 36), ("enter", 36), ("tab", 48), ("space", 49), ("spacebar", 49),
            ("delete", 51), ("backspace", 51), ("escape", 53), ("esc", 53),
            ("forwarddelete", 117), ("del", 117), ("home", 115), ("end", 119),
            ("pageup", 116), ("pagedown", 121), ("keypadenter", 76), ("numpadenter", 76),
            ("numpad0", 82), ("numpad1", 83), ("numpad2", 84), ("numpad3", 85), ("numpad4", 86),
            ("numpad5", 87), ("numpad6", 88), ("numpad7", 89), ("numpad8", 91), ("numpad9", 92),
            ("numpaddecimal", 65), ("numpadplus", 69), ("numpadminus", 78),
            ("numpadmultiply", 67), ("numpaddivide", 75), ("numpadequals", 81),
            ("left", 123), ("leftarrow", 123), ("right", 124), ("rightarrow", 124),
            ("down", 125), ("downarrow", 125), ("up", 126), ("uparrow", 126),
            ("f1", 122), ("f2", 120), ("f3", 99), ("f4", 118), ("f5", 96), ("f6", 97),
            ("f7", 98), ("f8", 100), ("f9", 101), ("f10", 109), ("f11", 103), ("f12", 111)]
        for (k, v) in named { m[k] = v }
        return m
    }()

    public static func keyCode(for name: String) -> UInt16? { keyCodes[name.lowercased()] }
    public static func modifier(for name: String) -> Modifier? { modifiers[name.lowercased()] }

    public static let returnKeyCode: UInt16 = 36
    public static let tabKeyCode: UInt16 = 48
}
