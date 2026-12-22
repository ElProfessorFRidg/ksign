//
//  UIApplication+open.swift
//  NimbleKit
//
//  Created by samara on 30.04.2025.
//

import UIKit.UIApplication

extension UIApplication {
	static public func open(_ url: URL) {
		Self.shared.open(url, options: [:])
	}
	
	static public func open(_ urlString: String) {
		guard let url = URL(string: urlString) else { return }
		Self.shared.open(url, options: [:])
	}
}
