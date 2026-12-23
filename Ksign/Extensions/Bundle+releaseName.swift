//
//  Bundle+releaseName.swift
//  Ksign
//

import Foundation

extension Bundle {
	/// The release this app comes from, such as "v1.7.5-beta.1 (abc1234)", set
	/// by the release workflow. Its version alone when built elsewhere.
	var releaseName: String {
		let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
		guard let name = infoDictionary?["KSBuild"] as? String, name.hasPrefix("v") else { return "\(version) (development)" }
		return name
	}
}
