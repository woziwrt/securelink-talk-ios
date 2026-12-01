/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (c) 2026 Petr Wozniak <petr.wozniak@gmail.com>
 *
 * This file is part of SecureLink, a modified version of linphone-iphone.
 */

import SwiftUI
import AVFoundation
import linphonesw

// MARK: - SecureLink: "Propojená zařízení" – the computers (and other phones) signed in to the person's account, linking a
// new computer by its QR code, and signing out all the others (1.3, navrhy/PAROVANI-ZARIZENI.md, SecureLinkLinking)

/// the row in Settings, under the PIN lock
struct LinkedDevicesRow: View {
	var body: some View {
		NavigationLink(destination: {
			LinkedDevicesFragment()
		}, label: {
			HStack {
				Image("desktop")
					.renderingMode(.template)
					.resizable()
					.foregroundStyle(Color.orangeMain500)
					.frame(width: 30, height: 30)
				VStack {
					Text("securelink_link_devices_title")
						.default_text_style_700(styleSize: 14)
						.frame(maxWidth: .infinity, alignment: .leading)
					Text("securelink_link_devices_subtitle")
						.default_text_style(styleSize: 14)
						.frame(maxWidth: .infinity, alignment: .leading)
						.multilineTextAlignment(.leading)
				}
				.padding(.horizontal, 5)
				Image("caret-right")
					.renderingMode(.template)
					.resizable()
					.foregroundStyle(Color.grayMain2c600)
					.frame(width: 25, height: 25)
			}
		})
	}
}

struct LinkedDevicesFragment: View {
	@ObservedObject private var coreContext = CoreContext.shared
	@Environment(\.dismiss) var dismiss

	/// the device list of each account (by its address); missing = loading, in failed = the server did not answer
	@State private var lists: [String: [SecureLinkLinking.Device]] = [:]
	@State private var failed: Set<String> = []
	@State private var showScanner = false
	@State private var logoutTarget: AccountModel?
	@State private var showLogoutConfirm = false
	@State private var working = false
	@State private var resultMessage = ""
	@State private var showResult = false

	var body: some View {
		VStack(spacing: 1) {
			Rectangle()
				.foregroundColor(Color.orangeMain500)
				.edgesIgnoringSafeArea(.top)
				.frame(height: 0)

			HStack {
				Image("caret-left")
					.renderingMode(.template)
					.resizable()
					.foregroundStyle(Color.orangeMain500)
					.frame(width: 25, height: 25, alignment: .leading)
					.padding(.all, 10)
					.padding(.top, 4)
					.padding(.leading, -10)
					.onTapGesture {
						dismiss()
					}

				Text("securelink_link_devices_title")
					.default_text_style_orange_800(styleSize: 16)
					.frame(maxWidth: .infinity, alignment: .leading)
					.padding(.top, 4)
					.lineLimit(1)

				Spacer()
			}
			.frame(maxWidth: .infinity)
			.frame(height: 50)
			.padding(.horizontal)
			.padding(.bottom, 4)
			.background(.white)

			ScrollView {
				VStack(spacing: 20) {
					Text("securelink_link_devices_intro")
						.default_text_style(styleSize: 14)
						.frame(maxWidth: .infinity, alignment: .leading)
						.multilineTextAlignment(.leading)

					Button(action: { showScanner = true }, label: {
						HStack {
							Image("qr-code")
								.renderingMode(.template)
								.resizable()
								.foregroundStyle(Color.white)
								.frame(width: 22, height: 22)
							Text("securelink_link_add_computer")
								.default_text_style_white_600(styleSize: 16)
								.frame(height: 32)
						}
						.frame(maxWidth: .infinity)
					})
					.padding(.horizontal, 16)
					.padding(.vertical, 6)
					.background(Color.orangeMain500)
					.cornerRadius(60)

					ForEach(coreContext.accounts.indices, id: \.self) { index in
						accountSection(coreContext.accounts[index])
					}
				}
				.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
				.padding(.all, 20)
				.frame(maxWidth: .infinity)
			}
			.background(Color.gray100)
			.alert(Text(LocalizedStringKey("securelink_link_logout_others_title")), isPresented: $showLogoutConfirm) {
				Button(LocalizedStringKey("securelink_link_logout_others_confirm"), role: .destructive) {
					if let target = logoutTarget { logoutOthers(target) }
				}
				Button(LocalizedStringKey("dialog_cancel"), role: .cancel) {}
			} message: {
				Text(logoutMessage)
			}
		}
		.background(Color.gray100)
		.navigationTitle("")
		.navigationBarHidden(true)
		.alert(resultMessage, isPresented: $showResult) {
			Button(LocalizedStringKey("securelink_signed_out_ok"), role: .cancel) {}
		}
		.fullScreenCover(isPresented: $showScanner) {
			LinkScannerView { code in
				showScanner = false
				// the confirmation comes above the app once the scanner has gone
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { SecureLinkLinking.handle(code) }
			}
		}
		.onAppear { reload() }
		.onReceive(NotificationCenter.default.publisher(for: SecureLinkLinking.devicesChanged)) { _ in
			// an approved computer signs in within seconds – ask again a little later
			DispatchQueue.main.asyncAfter(deadline: .now() + 5) { reload() }
		}
	}

	@ViewBuilder
	private func accountSection(_ model: AccountModel) -> some View {
		let several = coreContext.accounts.count > 1
		VStack(alignment: .leading, spacing: 12) {
			if several {
				Text(circleName(model))
					.default_text_style_700(styleSize: 15)
					.foregroundStyle(Color.orangeMain500)
			}
			Text(model.address)
				.default_text_style(styleSize: 13)
				.foregroundStyle(Color.grayMain2c500)

			if let devices = lists[model.address] {
				if devices.isEmpty {
					Text("securelink_link_devices_none")
						.default_text_style(styleSize: 14)
				}
				ForEach(devices.indices, id: \.self) { index in
					deviceRow(devices[index])
				}
			} else if failed.contains(model.address) {
				Text("securelink_link_devices_failed")
					.default_text_style(styleSize: 14)
					.foregroundStyle(Color.redDanger500)
			} else {
				ProgressView()
					.frame(maxWidth: .infinity)
			}

			Button(action: {
				logoutTarget = model
				showLogoutConfirm = true
			}, label: {
				Text(working ? LocalizedStringKey("securelink_link_working") : LocalizedStringKey("securelink_link_logout_others"))
					.foregroundStyle(Color.redDanger500)
					.default_text_style_600(styleSize: 15)
					.frame(height: 32)
					.frame(maxWidth: .infinity)
			})
			.disabled(working)
			.padding(.horizontal, 16)
			.padding(.vertical, 6)
			.overlay(RoundedRectangle(cornerRadius: 60).inset(by: 0.5).stroke(Color.redDanger500, lineWidth: 1))
		}
		.padding(.vertical, 20)
		.padding(.horizontal, 20)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(.white)
		.cornerRadius(15)
	}

	private func deviceRow(_ device: SecureLinkLinking.Device) -> some View {
		let platform = device.platform.lowercased()
		let isPhone = platform == "ios" || platform == "android"
		return HStack(alignment: .top) {
			Image(isPhone ? "device-mobile-camera" : "desktop")
				.renderingMode(.template)
				.resizable()
				.foregroundStyle(Color.grayMain2c600)
				.frame(width: 26, height: 26)
			VStack(alignment: .leading, spacing: 2) {
				Text(SecureLinkLinking.platformName(device.platform, device: device.device))
					.default_text_style_700(styleSize: 14)
				if !device.app.isEmpty {
					Text(String(format: NSLocalizedString("securelink_link_device_app", comment: ""), device.app))
						.default_text_style(styleSize: 13)
				}
				Text(String(format: NSLocalizedString("securelink_link_device_seen", comment: ""), seenText(device.seen)))
					.default_text_style(styleSize: 13)
					.foregroundStyle(Color.grayMain2c500)
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
	}

	private var logoutMessage: String {
		let circle = logoutTarget.map { circleName($0) } ?? ""
		return String(format: NSLocalizedString("securelink_link_logout_others_message", comment: ""), circle)
	}

	private func circleName(_ model: AccountModel) -> String {
		let name = SecureLinkAccounts.setting(model.account, "org_name")
		return name.isEmpty ? (model.account.params?.domain ?? model.address) : name
	}

	/// the server's time of the device's last sign-in (seconds; milliseconds tolerated)
	private func seenText(_ seen: Int) -> String {
		guard seen > 0 else { return NSLocalizedString("securelink_link_device_seen_unknown", comment: "") }
		let seconds = seen > 100_000_000_000 ? TimeInterval(seen) / 1000 : TimeInterval(seen)
		let formatter = DateFormatter()
		formatter.dateStyle = .medium
		formatter.timeStyle = .short
		return formatter.string(from: Date(timeIntervalSince1970: seconds))
	}

	private func reload() {
		for model in coreContext.accounts {
			let key = model.address
			SecureLinkLinking.devices(model.account) { devices in
				if let devices = devices {
					lists[key] = devices
					failed.remove(key)
				} else {
					lists.removeValue(forKey: key)
					failed.insert(key)
				}
			}
		}
	}

	private func logoutOthers(_ model: AccountModel) {
		working = true
		SecureLinkLinking.logoutOthers(model.account) { stored in
			working = false
			resultMessage = NSLocalizedString(stored ? "securelink_link_logout_others_done" : "securelink_link_logout_others_failed", comment: "")
			showResult = true
			// the server needs a moment to drop the old sign-ins
			DispatchQueue.main.asyncAfter(deadline: .now() + 3) { reload() }
		}
	}
}

// MARK: - the scanner for a computer's QR code

struct LinkScannerView: View {
	let onCode: (String) -> Void
	@Environment(\.dismiss) var dismiss
	@State private var cameraAllowed: Bool?
	@State private var otherCode = false

	var body: some View {
		ZStack(alignment: .top) {
			Color.black
			if cameraAllowed == true {
				LinkScanner(onCode: onCode, onOther: { otherCode = true })
			}
			VStack(spacing: 16) {
				HStack {
					Button {
						dismiss()
					} label: {
						Image("caret-left")
							.renderingMode(.template)
							.resizable()
							.foregroundStyle(Color.white)
							.frame(width: 25, height: 25, alignment: .leading)
							.padding(.all, 10)
							.padding(.leading, -10)
					}
					Spacer()
				}
				.padding()
				.padding(.top, 50)

				Text(LocalizedStringKey(cameraAllowed == false ? "securelink_link_camera_denied"
										: otherCode ? "securelink_link_not_a_link_code" : "securelink_link_scan_hint"))
					.default_text_style_white_600(styleSize: 17)
					.multilineTextAlignment(.center)
					.padding(.horizontal, 30)
					.padding(.vertical, 10)
					.background(Color.black.opacity(0.55))
					.cornerRadius(15)
					.padding(.horizontal, 20)
			}
		}
		.edgesIgnoringSafeArea(.all)
		.onAppear {
			switch AVCaptureDevice.authorizationStatus(for: .video) {
			case .authorized:
				cameraAllowed = true
			case .notDetermined:
				AVCaptureDevice.requestAccess(for: .video) { granted in
					DispatchQueue.main.async { cameraAllowed = granted }
				}
			default:
				cameraAllowed = false
			}
		}
	}
}

/// the app's camera view (QRScannerController) with a delegate that takes only pairing codes – a sign-in QR code scanned
/// here must not sign the phone in elsewhere
struct LinkScanner: UIViewControllerRepresentable {
	let onCode: (String) -> Void
	let onOther: () -> Void

	func makeUIViewController(context: Context) -> QRScannerController {
		let controller = QRScannerController()
		controller.delegate = context.coordinator
		return controller
	}

	func updateUIViewController(_ uiViewController: QRScannerController, context: Context) {
	}

	func makeCoordinator() -> LinkScanDelegate {
		LinkScanDelegate(onCode: onCode, onOther: onOther)
	}

	static func dismantleUIViewController(_ uiViewController: QRScannerController, coordinator: LinkScanDelegate) {
		let session = uiViewController.captureSession
		DispatchQueue.global(qos: .background).async { session.stopRunning() }
	}
}

final class LinkScanDelegate: NSObject, AVCaptureMetadataOutputObjectsDelegate {
	private let onCode: (String) -> Void
	private let onOther: () -> Void
	private var done = false

	init(onCode: @escaping (String) -> Void, onOther: @escaping () -> Void) {
		self.onCode = onCode
		self.onOther = onOther
	}

	func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
		guard !done else { return }
		for object in metadataObjects {
			guard let code = object as? AVMetadataMachineReadableCodeObject, code.type == .qr, let text = code.stringValue else { continue }
			if SecureLinkLinking.isLinkCode(text) {
				done = true
				onCode(text)
				return
			}
			onOther()
		}
	}
}

// MARK: - "Add a computer to your account?" – nothing is approved without the owner's tap on Add

struct LinkDeviceConfirmView: View {
	let pairing: SecureLinkLinking.Pairing
	let close: () -> Void

	private enum Phase { case asking, working, approved, failed }
	@State private var phase = Phase.asking

	var body: some View {
		ScrollView {
			VStack(spacing: 20) {
				Image("desktop")
					.renderingMode(.template)
					.resizable()
					.foregroundStyle(Color.orangeMain500)
					.frame(width: 64, height: 64)
					.padding(.top, 30)

				Text("securelink_link_confirm_title")
					.default_text_style_800(styleSize: 20)
					.multilineTextAlignment(.center)

				VStack(spacing: 4) {
					Text(pairing.name.isEmpty ? SecureLinkLinking.platformName(pairing.platform) : pairing.name)
						.default_text_style_800(styleSize: 18)
						.foregroundStyle(Color.orangeMain500)
					Text(SecureLinkLinking.platformName(pairing.platform))
						.default_text_style(styleSize: 15)
				}
				.multilineTextAlignment(.center)

				VStack(spacing: 4) {
					Text(String(format: NSLocalizedString("securelink_link_confirm_account", comment: ""), pairing.circle))
						.default_text_style_700(styleSize: 15)
					Text(pairing.accountAddress)
						.default_text_style(styleSize: 13)
						.foregroundStyle(Color.grayMain2c500)
				}
				.multilineTextAlignment(.center)

				HStack(alignment: .top, spacing: 10) {
					Image("warning-circle")
						.renderingMode(.template)
						.resizable()
						.foregroundStyle(Color.redDanger600)
						.frame(width: 24, height: 24)
					Text("securelink_link_confirm_warning")
						.default_text_style_700(styleSize: 15)
						.foregroundStyle(Color.redDanger600)
						.frame(maxWidth: .infinity, alignment: .leading)
						.multilineTextAlignment(.leading)
				}
				.padding(14)
				.background(Color.redDanger200.opacity(0.45))
				.cornerRadius(12)

				switch phase {
				case .asking, .working:
					if phase == .working {
						ProgressView()
					}
					Button(action: { decide(true) }, label: {
						Text("securelink_link_confirm_add")
							.default_text_style_white_600(styleSize: 17)
							.frame(height: 36)
							.frame(maxWidth: .infinity)
					})
					.disabled(phase == .working)
					.padding(.horizontal, 16)
					.padding(.vertical, 6)
					.background(Color.orangeMain500)
					.cornerRadius(60)

					Button(action: { decide(false) }, label: {
						Text("securelink_link_confirm_decline")
							.default_text_style_orange_600(styleSize: 17)
							.frame(height: 36)
							.frame(maxWidth: .infinity)
					})
					.disabled(phase == .working)
					.padding(.horizontal, 16)
					.padding(.vertical, 6)
					.overlay(RoundedRectangle(cornerRadius: 60).inset(by: 0.5).stroke(Color.orangeMain500, lineWidth: 1))
				case .approved, .failed:
					Text(LocalizedStringKey(phase == .approved ? "securelink_link_approved" : "securelink_link_approve_failed"))
						.default_text_style_700(styleSize: 15)
						.foregroundStyle(phase == .approved ? Color.greenSuccess700 : Color.redDanger500)
						.multilineTextAlignment(.center)
					Button(action: close, label: {
						Text("securelink_link_done")
							.default_text_style_white_600(styleSize: 17)
							.frame(height: 36)
							.frame(maxWidth: .infinity)
					})
					.padding(.horizontal, 16)
					.padding(.vertical, 6)
					.background(Color.orangeMain500)
					.cornerRadius(60)
				}
			}
			.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
			.padding(.horizontal, 24)
			.padding(.bottom, 30)
			.frame(maxWidth: .infinity)
		}
		.background(Color.white)
		.onDisappear { SecureLinkLinking.confirmationClosed() }
	}

	private func decide(_ approve: Bool) {
		phase = .working
		SecureLinkLinking.decide(pairing, approve: approve) { accepted in
			if approve {
				phase = accepted ? .approved : .failed
			} else {
				close()   // declined, or the pairing simply expires on the server in 10 minutes
			}
		}
	}
}
