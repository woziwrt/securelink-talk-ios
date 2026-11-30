/*
 * Copyright (c) 2010-2023 Belledonne Communications SARL.
 *
 * This file is part of Linphone
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

import linphonesw
import Foundation
import SwiftUI
import AVFoundation

struct QRScanner: UIViewControllerRepresentable {
	
	@Binding var result: String
	
	func makeUIViewController(context: Context) -> QRScannerController {
		let controller = QRScannerController()
		controller.delegate = context.coordinator
		
		return controller
	}
	
	func makeCoordinator() -> Coordinator {
		Coordinator($result)
	}
	
	func updateUIViewController(_ uiViewController: QRScannerController, context: Context) {
	}
}

class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
	
	private var coreContext = CoreContext.shared
	
	@Binding var scanResult: String
	private var lastResult: String = ""
	
	private var mCoreDelegate: CoreDelegate?
	
	init(_ scanResult: Binding<String>) {
		self._scanResult = scanResult
		super.init()
		
		addDelegate()
	}
	
	func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
		
		// Check if the metadataObjects array is not nil and it contains at least one object.
		if metadataObjects.isEmpty {
			scanResult = "Scan a QR code"
			return
		}
		
		// Get the metadata object.
		guard let metadataObj = metadataObjects[0] as? AVMetadataMachineReadableCodeObject else {
			return
		}
		
		if metadataObj.type == AVMetadataObject.ObjectType.qr,
		   let result = metadataObj.stringValue {
			if !result.isEmpty && result != lastResult {
				// SecureLink: a computer asking to join this account – confirmed on its own screen, never here
				if SecureLinkLinking.isLinkCode(result) {
					lastResult = result
					SecureLinkLinking.handle(result)
					return
				}
				if let url = NSURL(string: result) {
					// SecureLink: a personal invitation (https://<install host>/i/<token>, asks for the code sent by SMS) and the
					// review page (/r/<code>) are web pages, not logins – a new user scanned the invitation with the app and got
					// "login failed" (17. 10.); open them in Safari
					if URIHandler.isAllowedProvisioning(result), (url as URL).scheme == "https", ["/i/", "/r/"].contains(where: { (url as URL).path.hasPrefix($0) }) {
						lastResult = result
						DispatchQueue.main.async {
							UIApplication.shared.open(url as URL)
						}
						return
					}
					if UIApplication.shared.canOpenURL(url as URL) && URIHandler.isAllowedProvisioning(result) {   // SecureLink: our servers only
						lastResult = result
						coreContext.doOnCoreQueue { core in
							// SecureLink: already signed in – "Add account" + QR adds the second server's account; remote
							// provisioning would overwrite the first one (it always writes proxy_0)
							if SecureLinkAccounts.enabled && !core.accountList.isEmpty {
								SecureLinkAccounts.addFromProvisioning(result) { added in
									DispatchQueue.main.async {
										ToastViewModel.shared.show(added ? "Success_qr_code_validated" : (SecureLinkAccounts.lastRefusal ?? "Failed_uri_handler_bad_config_address"),
															   duration: SecureLinkAccounts.lastRefusal == nil ? 2 : 7)
									}
									// closes the sign-in screen and the side menu, reloads the lists (ContentView)
									NotificationCenter.default.post(name: NSNotification.Name("DefaultAccountChanged"), object: nil)
								}
								return
							}
							try? core.setProvisioninguri(newValue: result)
							core.stop()
							try? core.start()
						}
					} else {
						DispatchQueue.main.async {
							ToastViewModel.shared.show("Invalide URI")
						}
					}
				} else {
					DispatchQueue.main.async {
						ToastViewModel.shared.show("Invalide URI")
					}
				}
			}
		}
	}
	
	func addDelegate() {
		mCoreDelegate = CoreDelegateStub(
			onConfiguringStatus: { (_: Core, status: ConfiguringState, message: String) in
				Log.info("New configuration state is \(status) = \(message)")
				self.handleConfigurationChanged(status: status)
			}
		)
		
		if let delegate = mCoreDelegate {
			coreContext.doOnCoreQueue { core in
				core.addDelegate(delegate: delegate)
			}
		}
	}
	
	func handleConfigurationChanged(status: ConfiguringState) {
		switch status {
		case .Successful:
			DispatchQueue.main.async {
				ToastViewModel.shared.show("Success_qr_code_validated")
			}
		case .Failed:
			// SecureLink: the code was read fine – the server refused it (used once already, expired) or was unreachable
			DispatchQueue.main.async {
				ToastViewModel.shared.show("securelink_qr_login_failed")
			}
		default:
			break
		}
	}
}
