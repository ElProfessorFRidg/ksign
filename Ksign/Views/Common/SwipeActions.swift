//
//  SwipeActions.swift
//  Ksign
//

import SwiftUI

/// Buttons for `.swipeActions` in a list.
enum SwipeActions {
	/// Red "Delete" button, without the `.destructive` role on purpose.
	///
	/// With that role the list takes the row out by itself as soon as the
	/// button is tapped, before the data changes. Here the data often follows
	/// a moment later (Core Data, files deleted in the background) and other
	/// work updates the same list meanwhile (import, signing): the row was
	/// then removed twice, and UIKit ended the app with "attempt to delete
	/// item 35 from section 0 which only contains 35 items". Without the role
	/// only the data removes rows.
	@ViewBuilder
	static func delete(_ action: @escaping () -> Void) -> some View {
		Button {
			action()
		} label: {
			Label(.localized("Delete"), systemImage: "trash")
		}
		.tint(.red)
	}
}
