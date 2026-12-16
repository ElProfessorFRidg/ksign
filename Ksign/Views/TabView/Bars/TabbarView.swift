//
//  TabbarView.swift
//  feather
//
//  Created by samara on 23.03.2025.
//

import SwiftUI
import Combine

struct TabbarView: View {
	@State private var selectedTab: TabEnum = .sources
	@State private var _updateCount = 0

	var body: some View {
		TabView(selection: $selectedTab) {
			ForEach(TabEnum.defaultTabs, id: \.hashValue) { tab in
				TabEnum.view(for: tab)
					.tabItem {
						Label(tab.title, systemImage: tab.icon)
					}
					.badge(tab == .appstore ? _updateCount : 0)
					.tag(tab)
			}
		}
		.onReceive(AppPresenceStore.shared.$updates.map(\.count).removeDuplicates()) { count in
			_updateCount = count
		}
	}
}
