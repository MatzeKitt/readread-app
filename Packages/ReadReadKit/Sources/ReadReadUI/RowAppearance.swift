import SwiftUI

/// The parts of the environment that decide which colours a timeline row resolves to.
///
/// The timeline's rows are hosted views, and they are handed the list's environment as a copy
/// taken when the row is built — see `TimelineTable` and `TimelineCollection`. That copy carries
/// the colour scheme with it, and it wins over the scheme the hosting view would pick up from its
/// window. A row built in light mode therefore keeps resolving `.primary` to black after the
/// switch to dark, and its text disappears into the background, until something rebuilds it.
///
/// So the lists compare this across environment updates and rebuild every row they hold when it
/// changes. Only what changes colours is in here: anything else in the environment changing is no
/// reason to rebuild rows that would come out the same.
struct RowAppearance: Equatable {

    var colorScheme: ColorScheme
    var contrast: ColorSchemeContrast

    init(_ environment: EnvironmentValues) {
        colorScheme = environment.colorScheme
        contrast = environment.colorSchemeContrast
    }
}
