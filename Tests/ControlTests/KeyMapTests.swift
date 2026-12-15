import Testing
import Foundation
@testable import Control

@Suite struct KeyMapTests {
    @Test func coversLettersDigitsAndFunctionKeys() {
        for c in "abcdefghijklmnopqrstuvwxyz0123456789" { #expect(KeyMap.keyCode(for: String(c)) != nil, "\(c)") }
        for i in 1...12 { #expect(KeyMap.keyCode(for: "f\(i)") != nil, "f\(i)") }
    }
    @Test func coversNamedAndPunctuationKeys() {
        for n in ["return", "tab", "space", "escape", "delete", "backspace", "left", "right", "up", "down",
                  "-", "=", "[", "]", "\\", ";", "'", ",", ".", "/", "`"] {
            #expect(KeyMap.keyCode(for: n) != nil, "\(n)")
        }
    }
    @Test func knownCodes() {
        #expect(KeyMap.keyCode(for: "return") == 36)
        #expect(KeyMap.keyCode(for: "T") == 17)
        #expect(KeyMap.keyCode(for: "esc") == 53)
        #expect(KeyMap.keyCode(for: "f12") == 111)
        #expect(KeyMap.keyCode(for: "left") == 123)
    }
    @Test func keyCodesAreUniquePerPhysicalKey() {
        let canonical = ["a","s","d","f","h","g","z","x","c","v","b","q","w","e","r","y","t","o","u","i","p","l","j","k","n","m",
                         "0","1","2","3","4","5","6","7","8","9","f1","f2","f3","f4","f5","f6","f7","f8","f9","f10","f11","f12"]
        let codes = canonical.compactMap { KeyMap.keyCode(for: $0) }
        #expect(codes.count == canonical.count && Set(codes).count == codes.count)
    }
    @Test func modifiers() {
        #expect(KeyMap.modifier(for: "cmd")?.keyCode == 55)
        #expect(KeyMap.modifier(for: "Shift")?.keyCode == 56)
        #expect(KeyMap.modifier(for: "alt")?.flag == .option)
        #expect(KeyMap.modifier(for: "ctrl")?.keyCode == 59)
        #expect(KeyMap.modifier(for: "t") == nil)
    }
    @Test func blenderNumpadAndNavigationKeys() {
        let expected: [String: UInt16] = [
            "numpad0": 82, "numpad1": 83, "numpad2": 84, "numpad3": 85, "numpad4": 86, "numpad5": 87,
            "numpad6": 88, "numpad7": 89, "numpad8": 91, "numpad9": 92, "numpaddecimal": 65,
            "numpadplus": 69, "numpadminus": 78, "numpadenter": 76, "forwarddelete": 117,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121]
        for (name, code) in expected { #expect(KeyMap.keyCode(for: name) == code, "\(name)") }
        #expect(KeyMap.keyCode(for: "NumPad0") == 82)
    }
    @Test func aliasesResolveToSameKey() {
        #expect(KeyMap.keyCode(for: "enter") == KeyMap.keyCode(for: "return"))
        #expect(KeyMap.keyCode(for: "esc") == KeyMap.keyCode(for: "escape"))
        #expect(KeyMap.keyCode(for: "del") != nil && KeyMap.keyCode(for: "backspace") == 51)
        #expect(KeyMap.modifier(for: "opt") == KeyMap.modifier(for: "alt"))
        #expect(KeyMap.modifier(for: "option") == KeyMap.modifier(for: "alt"))
        #expect(KeyMap.modifier(for: "control") == KeyMap.modifier(for: "ctrl"))
        #expect(KeyMap.modifier(for: "command") == KeyMap.modifier(for: "cmd"))
    }
}
