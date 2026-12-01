/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (c) 2026 Petr Wozniak <petr.wozniak@gmail.com>
 *
 * This file is part of SecureLink, a modified version of linphone-iphone.
 */

import Foundation
import UIKit
import Security
import SwiftUI
import linphonesw

/// Another device of the same person (1.3, navrhy/PAROVANI-ZARIZENI.md; server instalator/files/link.php): one person is one
/// account on all their devices. A new computer shows the QR code securelink-link://<host>/l/<id>, the owner's phone –
/// already signed in – scans it, shows what asks to be added and, only after an explicit tap, approves it; the server then
/// gives the computer a one-time sign-in. The QR code carries no secret: whoever photographs it gets nothing, and only a
/// phone signed in to the account (HTTP digest with its own login, as the directory) can approve.
/// "Sign out all other devices" gives the account a new password; this phone takes it at once and stays signed in.
/// Never logged: the pairing id, the password, ha1.
enum SecureLinkLinking {
	static let scheme = "securelink-link"

	/// a scanned or opened pairing code: the circle's server and the pairing id (32 hex characters)
	struct Request {
		let host: String
		let id: String
	}

	/// what asks to be added (GET /link/<id>/info) and whose account it would join
	struct Pairing {
		let request: Request
		let name: String
		let platform: String
		let circle: String
		let accountAddress: String
		fileprivate let login: Login
	}

	/// one signed-in device of the account (GET /link/devices)
	struct Device: Hashable {
		let platform: String
		let device: String
		let app: String
		let seen: Int
	}

	fileprivate struct Login {
		let user: String
		let ha1: String
		let password: String
	}

	/// the scanner and the URL handler route by this before anything is logged (the code carries the pairing id)
	static func isLinkCode(_ text: String) -> Bool {
		return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(scheme + ":")
	}

	/// securelink-link://<host>/l/<id> – only our own servers (securelink.cc and below), as isAllowedProvisioning: a planted
	/// code must not send this account's login anywhere else
	static func parse(_ text: String) -> Request? {
		guard let comps = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
			  comps.scheme?.lowercased() == scheme, let host = comps.host?.lowercased(),
			  host == "securelink.cc" || host.hasSuffix(".securelink.cc"),
			  comps.port == nil, comps.user == nil, comps.password == nil, comps.query == nil, comps.fragment == nil else {
			return nil
		}
		let parts = comps.path.split(separator: "/", omittingEmptySubsequences: false)
		guard parts.count == 3, parts[0].isEmpty, parts[1] == "l" else { return nil }
		let id = parts[2].lowercased()
		guard id.count == 32, id.allSatisfy({ $0.isHexDigit }) else { return nil }
		return Request(host: host, id: id)
	}

	/// the hosts of the account's own server: its directory and uploads (what the app already sends its login to), its SIP
	/// domain and proxy; an account from remote provisioning has its directory in the phone-wide values
	static func hosts(_ core: Core, _ account: Account) -> Set<String> {
		var links = [SecureLinkAccounts.setting(account, "dir_url"), SecureLinkAccounts.setting(account, "upload_url")]
		let domain = account.params?.identityAddress?.domain ?? ""
		if SecureLinkAccounts.setting(account, "dir_url").isEmpty, let config = core.config {
			// SecureLink: the section SecureLinkAccounts reads the first profile's server values from
			if config.getString(section: "securelink_account", key: "domain", defaultString: "") == domain {
				links.append(config.getString(section: "securelink_account", key: "dir_url", defaultString: ""))
			}
			if core.accountList.count == 1 {
				links.append(config.getString(section: "misc", key: "contacts-vcard-list", defaultString: ""))
			}
		}
		var hosts = Set(links.compactMap { URL(string: $0)?.host?.lowercased() })
		hosts.insert(domain.lowercased())
		hosts.insert(account.params?.serverAddress?.domain?.lowercased() ?? "")
		hosts.remove("")
		return hosts
	}

	/// the account of this phone on [host] – one phone may hold several circles, each on its own server
	static func account(_ core: Core, host: String) -> Account? {
		return core.accountList.first { hosts(core, $0).contains(host.lowercased()) }
	}

	/// where the account's /link lives: the server of its directory (as /wipe), else its SIP domain
	private static func baseURL(_ core: Core, _ account: Account) -> String? {
		var dir = SecureLinkAccounts.setting(account, "dir_url")
		if dir.isEmpty, core.accountList.count == 1 {
			dir = core.config?.getString(section: "misc", key: "contacts-vcard-list", defaultString: "") ?? ""
		}
		if let url = URL(string: dir), let host = url.host, let scheme = url.scheme {
			#if DEBUG
			// the lab VM serves its directory on http://10.33.1.111:8080 (as SecureLinkAccounts.secureURL)
			if scheme == "http" { return "http://\(host)" + (url.port.map { ":\($0)" } ?? "") }
			#endif
			if scheme == "https" { return "https://\(host)" + (url.port.map { ":\($0)" } ?? "") }
		}
		guard let domain = account.params?.identityAddress?.domain, !domain.isEmpty else { return nil }
		return "https://\(domain)"
	}

	/// the account's login for HTTP digest (SHA-256), as the directory download. Core queue.
	fileprivate static func login(_ account: Account) -> Login? {
		// this circle's own login: findAuthInfo can return another circle's when the user name is the same on both
		guard let auth = SecureLinkAccounts.ownAuthInfo(account.core, account) else { return nil }
		let user = auth.username ?? ""
		let ha1 = (auth.algorithm ?? "").uppercased() == "SHA-256" ? (auth.ha1 ?? "") : ""
		let password = auth.password ?? ""
		guard !user.isEmpty, !(ha1.isEmpty && password.isEmpty) else { return nil }
		return Login(user: user, ha1: ha1, password: password)
	}

	private static func send(_ url: URL, method: String, json: [String: String]?, login: Login, done: @escaping (Int, Data?) -> Void) {
		var request = URLRequest(url: url, timeoutInterval: 30)   // the server waits up to 15 s for its worker
		request.httpMethod = method
		request.setValue("application/json", forHTTPHeaderField: "Accept")
		if method == "POST" {
			request.setValue("application/json", forHTTPHeaderField: "Content-Type")
			request.httpBody = json.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
		}
		SecureLinkAccounts.sendWithDigest(request, user: login.user, storedHa1: login.ha1, password: login.password, done: done)
	}

	// MARK: - a computer asks to be added

	/// a showing confirmation – the scanner sees the same code many times a second
	private static var busy = false

	/// A scanned or opened code: find this phone's account on that server, ask what wants to be added and show the
	/// confirmation. Nothing is approved here. Main thread.
	static func handle(_ text: String) {
		guard !busy else { return }
		guard let request = parse(text) else {
			Log.warn("[SecureLink Linking] not a pairing code of a SecureLink server – refused")
			toast(NSLocalizedString("securelink_link_bad_code", comment: ""))
			return
		}
		busy = true
		CoreContext.shared.doOnCoreQueue { core in
			guard let account = account(core, host: request.host), let login = login(account),
				  let url = URL(string: "https://\(request.host)/link/\(request.id)/info") else {
				Log.warn("[SecureLink Linking] no account of this phone is on \(request.host) – refused")
				DispatchQueue.main.async { busy = false }
				toast(String(format: NSLocalizedString("securelink_link_no_account", comment: ""), request.host))
				return
			}
			let circle = SecureLinkAccounts.circleName(core, account)
			let address = account.params?.identityAddress?.asStringUriOnly() ?? ""
			Log.info("[SecureLink Linking] a device asks to join the account on \(request.host)")
			send(url, method: "GET", json: nil, login: login) { code, data in
				let info = code == 200 ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
				DispatchQueue.main.async {
					guard let info = info else {
						busy = false
						Log.warn("[SecureLink Linking] the server answered \(code) to the pairing info")
						toast(NSLocalizedString(code == 404 ? "securelink_link_expired"
												: code == 401 || code == 403 ? "securelink_link_refused" : "securelink_link_failed", comment: ""))
						return
					}
					let pairing = Pairing(request: request, name: (info["name"] as? String) ?? "", platform: (info["platform"] as? String) ?? "computer",
										  circle: circle, accountAddress: address, login: login)
					presentConfirmation(pairing)
				}
			}
		}
	}

	/// the confirmation left the screen, however it went (a button, or the app replaced the screen under it)
	static func confirmationClosed() {
		busy = false
	}

	/// the owner's answer: approve (the computer gets its sign-in) or decline. [done] gets true on the main thread when the
	/// server took it
	static func decide(_ pairing: Pairing, approve: Bool, done: @escaping (Bool) -> Void) {
		// SecureLink: never behind the lock screen – the app lock is a window above everything, but be sure
		if approve && AppLock.shared.locked {
			Log.warn("[SecureLink Linking] the app is locked – not approving")
			done(false)
			return
		}
		guard let url = URL(string: "https://\(pairing.request.host)/link/\(pairing.request.id)/" + (approve ? "approve" : "decline")) else {
			done(false)
			return
		}
		send(url, method: "POST", json: nil, login: pairing.login) { code, _ in
			Log.info("[SecureLink Linking] \(approve ? "approving" : "declining") the device: \(code)")
			DispatchQueue.main.async { done(code == 200) }
		}
	}

	/// the confirmation above whatever is on screen (Settings, a conversation, the scanner's screen); the app lock's own
	/// window stays above it
	private static func presentConfirmation(_ pairing: Pairing) {
		let holder = ControllerHolder()
		let view = LinkDeviceConfirmView(pairing: pairing) {
			busy = false
			holder.controller?.dismiss(animated: true)
			NotificationCenter.default.post(name: devicesChanged, object: nil)
		}
		let controller = UIHostingController(rootView: view)
		controller.isModalInPresentation = true   // no swipe away – the owner answers with a button
		holder.controller = controller
		guard let top = mainViewController() else {
			busy = false
			return
		}
		top.present(controller, animated: true)
	}

	private final class ControllerHolder {
		weak var controller: UIViewController?
	}

	/// the top of the app's own window – never the lock screen's (a separate window above alerts)
	private static func mainViewController() -> UIViewController? {
		let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
		let main = windows.first { $0.isKeyWindow && $0.windowLevel == .normal } ?? windows.first { $0.windowLevel == .normal && !$0.isHidden }
		guard var top = main?.rootViewController else { return nil }
		while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
		return top
	}

	// MARK: - linked devices

	/// posted when a device may have been added or signed out – the list asks the server again
	static let devicesChanged = NSNotification.Name("SecureLinkLinkedDevicesChanged")

	/// the account's signed-in devices; nil = the server did not answer. Main thread in, main thread out.
	static func devices(_ account: Account, done: @escaping ([Device]?) -> Void) {
		CoreContext.shared.doOnCoreQueue { core in
			guard let base = baseURL(core, account), let url = URL(string: base + "/link/devices"), let login = login(account) else {
				DispatchQueue.main.async { done(nil) }
				return
			}
			send(url, method: "GET", json: nil, login: login) { code, data in
				let json = code == 200 ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
				let list = (json?["devices"] as? [[String: Any]])?.map { entry in
					Device(platform: (entry["platform"] as? String) ?? "", device: (entry["device"] as? String) ?? "",
						   app: (entry["app"] as? String) ?? "", seen: (entry["seen"] as? NSNumber)?.intValue ?? 0)
				}
				if list == nil { Log.warn("[SecureLink Linking] the device list answered \(code)") }
				DispatchQueue.main.async { done(list) }
			}
		}
	}

	/// "Sign out all other devices": the server gives the account a new password and drops every other device's sign-in
	/// (devices share one secret, so one cannot be signed out alone). This phone takes the new password at once and
	/// registers again – the server dropped its registration too. Its own instance stays in "keep", so its message keys stay.
	/// [done] on the main thread: true when this phone has the new password.
	static func logoutOthers(_ account: Account, done: @escaping (Bool) -> Void) {
		CoreContext.shared.doOnCoreQueue { core in
			guard let base = baseURL(core, account), let url = URL(string: base + "/link/logout-others"), let login = login(account) else {
				DispatchQueue.main.async { done(false) }
				return
			}
			let identity = account.params?.identityAddress?.asStringUriOnly() ?? ""
			// SecureLink: one request id per tap (never logged). The server's worker may answer after link.php gave up (503)
			// and still change the password; the same request with the same rid then gets that stored answer (5 min) –
			// without it this phone would never learn the new password and be signed out with the others
			guard let rid = requestId() else {
				DispatchQueue.main.async { done(false) }
				return
			}
			var body: [String: String] = ["rid": rid]
			if let instance = instanceId(core) { body["keep"] = instance }
			Log.warn("[SecureLink Linking] signing out all other devices of \(identity)")
			func attempt(_ number: Int) {
				send(url, method: "POST", json: body, login: login) { code, data in
					if (code == 503 || code == 0) && number < 1 + logoutRetries {
						Log.warn("[SecureLink Linking] signing out the other devices: \(code), asking again (\(number)/\(logoutRetries))")
						DispatchQueue.global().asyncAfter(deadline: .now() + 5) { attempt(number + 1) }
						return
					}
					let json = code == 200 ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } : nil
					guard let password = json?["password"] as? String, !password.isEmpty else {
						Log.error("[SecureLink Linking] signing out the other devices failed: \(code)")
						DispatchQueue.main.async { done(false) }
						return
					}
					CoreContext.shared.doOnCoreQueue { core in
						let stored = takeNewPassword(core, identity: identity, password: password)
						DispatchQueue.main.async { done(stored) }
					}
				}
			}
			attempt(1)
		}
	}

	/// repeats of the same "sign out the others" after a 503 or no answer, ~5 s apart
	private static let logoutRetries = 3

	/// 32 lowercase hex characters from the system's secure random source (the server takes 24–64)
	private static func requestId() -> String? {
		var bytes = [UInt8](repeating: 0, count: 16)
		guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
		return bytes.map { String(format: "%02x", $0) }.joined()
	}

	/// the account's auth info gets the new password (SHA-256, the old ha1 is wrong now) and the account registers again.
	/// addAuthInfo replaces the auth info of the same user, realm and domain. Core queue.
	private static func takeNewPassword(_ core: Core, identity: String, password: String) -> Bool {
		guard let account = core.accountList.first(where: { $0.params?.identityAddress?.asStringUriOnly() == identity }),
			  let old = SecureLinkAccounts.ownAuthInfo(core, account), let fresh = old.clone() else {
			Log.error("[SecureLink Linking] the account is gone – the new password could not be stored")
			return false
		}
		fresh.password = password
		fresh.ha1 = nil
		fresh.algorithm = "SHA-256"
		core.addAuthInfo(info: fresh)
		account.refreshRegister()
		Log.info("[SecureLink Linking] other devices signed out, \(identity) signs in again with the new password")
		return true
	}

	/// this phone's +sip.instance (liblinphone keeps it in misc/uuid), as the server's GRUU and LIME user id have it
	private static func instanceId(_ core: Core) -> String? {
		var uuid = (core.config?.getString(section: "misc", key: "uuid", defaultString: "") ?? "").lowercased()
		if uuid.hasPrefix("urn:uuid:") { uuid = String(uuid.dropFirst(9)) }
		guard uuid.count == 36, uuid.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
		return "urn:uuid:" + uuid
	}

	// MARK: - texts

	/// "Windows", "Mac", "iPhone"… for the platform the server reports
	static func platformName(_ platform: String, device: String = "") -> String {
		switch platform.lowercased() {
		case "windows": return "Windows"
		case "mac": return "Mac"
		case "linux": return "Linux"
		case "ios": return device.lowercased() == "ipad" ? "iPad" : "iPhone"
		case "android": return "Android"
		default: return NSLocalizedString("securelink_link_platform_computer", comment: "")
		}
	}

	private static func toast(_ sentence: String) {
		DispatchQueue.main.async {
			ToastViewModel.shared.show("SL:" + sentence, duration: 7)
		}
	}
}
