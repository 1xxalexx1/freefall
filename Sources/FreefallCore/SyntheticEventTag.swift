/// Marker stamped into `eventSourceUserData` of every CGEvent Freefall synthesizes,
/// so the human-hijack event tap can tell its own events from real input.
public enum SyntheticEventTag {
    /// ASCII "FREEFALL".
    public static let value: Int64 = 0x4652454546414C4C
}
