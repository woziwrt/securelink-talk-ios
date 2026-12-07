/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (c) 2026 Petr Wozniak <petr.wozniak@gmail.com>
 *
 * This file is part of SecureLink, a modified version of linphone-iphone.
 */

import Foundation
import UIKit
import CryptoKit
import linphonesw

/// One phone, two servers (two employers, navrhy/DVA-SERVERY-JEDEN-TELEFON.md; as SecureLinkAccounts.kt on Android):
/// a sign-in link from a second server adds an account next to the first one instead of overwriting it. Remote
/// provisioning cannot do that – the profile always writes proxy_0 – so the app downloads the profile itself and builds
/// the account through the API. The server's own values (directory, uploads, support…) travel in the profile's
/// securelink_account section and stay with the account.
enum SecureLinkAccounts {
	private static let section = "securelink_account"
	private static let paramPrefix = "sl_"
	private static let keys = ["domain", "org_name", "dir_url", "upload_url", "admin_uri", "support_email", "privacy_url",
							   "terms_url", "request_url", "my_name", "allow_other_circles",
							   // the administrator to call when the phone is lost (B6, server v2 7. 11. 2026)
							   "emergency_name", "emergency_phone", "emergency_email"]

	/// why the last sign-in link was refused, for the message the user sees (nil = a plain failure)
	static var lastRefusal: String?

	/// more circles on one phone – in every build since 1.1 (Petr 2. 11. 2026: Martin supports several customers from one
	/// phone; App Review must see what customers get). Each server decides with allow_other_circles.
	static var enabled: Bool { true }

	/// the server value [key] of the account (securelink_account in its profile), "" when it has none
	static func setting(_ account: Account?, _ key: String) -> String {
		return account?.params?.getCustomParam(key: paramPrefix + key) ?? ""
	}

	/// The login of [account] on its own server. account.findAuthInfo() matches the user name only: with the same user
	/// name in two circles the second one got the first one's login – its directory answered 401 and stayed empty without
	/// a word, and removing one circle would have taken the other one's login (1. 12. 2026, iPhone 11 with n1 + .191).
	static func ownAuthInfo(_ core: Core?, _ account: Account) -> AuthInfo? {
		let user = account.params?.identityAddress?.username ?? ""
		let domain = account.params?.identityAddress?.domain ?? ""
		if let core = core, !user.isEmpty,
		   let own = core.authInfoList.first(where: { $0.username == user && ($0.domain == domain || $0.realm == domain) }) {
			return own
		}
		return account.findAuthInfo()
	}

	/// liblinphone downloads a vCard list holding only a raw pointer to it (FriendList::synchronizeFriendsFromServer):
	/// a list removed while its download ran crashed the app as soon as the server asked for the password (iPhone 11,
	/// 7. 12. 2026: a wiped circle at start). A removed list is kept alive two minutes, long enough for that download.
	/// Core queue.
	private static var removedLists: [FriendList] = []
	static func removeFriendList(_ core: Core, _ list: FriendList) {
		removedLists.append(list)
		core.removeFriendList(list: list)
		DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
			CoreContext.shared.doOnCoreQueue { _ in removedLists.removeAll { $0 === list } }
		}
	}

	/// Only the login of this user name on this server, never liblinphone's guess – for removing one.
	static func exactAuthInfo(_ core: Core, _ account: Account) -> AuthInfo? {
		let user = account.params?.identityAddress?.username ?? ""
		let domain = account.params?.identityAddress?.domain ?? ""
		guard !user.isEmpty else { return nil }
		return core.authInfoList.first(where: { $0.username == user && ($0.domain == domain || $0.realm == domain) })
	}

	/// Removes [account] with its data. liblinphone then deletes the account's logins by user name only
	/// (Core::findAuthInfo) and so also the login of another circle with the same user name – that circle asked for a
	/// password at its next registration (desktop, Zenbook, 7. 12. 2026). The other circles' logins are kept aside and
	/// put back once liblinphone is done (it deletes them when the server confirms the unregistration). Core queue.
	static func removeAccount(_ core: Core, _ account: Account) {
		let removed = account.params?.identityAddress?.asStringUriOnly() ?? ""
		let kept = core.accountList
			.filter { ($0.params?.identityAddress?.asStringUriOnly() ?? "") != removed }
			.compactMap { exactAuthInfo(core, $0)?.clone() }
		core.removeAccountWithData(account: account)
		guard !kept.isEmpty else { return }
		for delay in [0.0, 0.25, 0.5, 1, 2, 5, 10, 60] {
			DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
				CoreContext.shared.doOnCoreQueue { core in restoreLogins(core, kept) }
			}
		}
	}

	private static func restoreLogins(_ core: Core, _ kept: [AuthInfo]) {
		for login in kept {
			// only for a circle still on the phone, and only when its login is gone
			let owner = core.accountList.contains { $0.params?.identityAddress?.username == login.username
				&& ($0.params?.identityAddress?.domain == login.domain || $0.params?.identityAddress?.domain == login.realm) }
			let present = core.authInfoList.contains { $0.username == login.username && $0.domain == login.domain
				&& $0.realm == login.realm }
			guard owner && !present else { continue }
			Log.warn("[SecureLink Accounts] the login of \(login.username ?? "")@\(login.domain ?? "") went with the removed circle – put back")
			core.addAuthInfo(info: login)
		}
	}

	/// The directory address of [account]: its own value, else – a circle signed in before the value existed – the
	/// phone-wide profile of its domain. "" = none (logged: before, such a circle silently never loaded its people).
	static func directoryURL(_ core: Core?, _ account: Account) -> String {
		let own = setting(account, "dir_url")
		if !own.isEmpty { return own }
		let domain = account.params?.identityAddress?.domain ?? ""
		if let config = core?.config, !domain.isEmpty {
			if config.getString(section: section, key: "domain", defaultString: "") == domain {
				let wide = config.getString(section: section, key: "dir_url", defaultString: "")
				if !wide.isEmpty { return wide }
			}
			// exactly this circle's host: n1's domain securelink.cc is the parent of every other circle's
			// (copservis.securelink.cc) – a suffix match gave n1 the copservis directory, refused with 401 (iPhone 16, 1. 12.)
			let vcard = config.getString(section: "misc", key: "contacts-vcard-list", defaultString: "")
			if let host = URL(string: vcard)?.host, host == domain { return vcard }
		}
		// every SecureLink server serves its directory at https://<domain>/dir (the web host is the SIP domain)
		if !domain.isEmpty, domain == "securelink.cc" || domain.hasSuffix(".securelink.cc") { return "https://\(domain)/dir" }
		return ""
	}

	/// A conversation whose record the chat server dropped (fewer metadata, securelink-metadata-cleanup) and the other side
	/// started again: liblinphone keeps its subscription to that conversation's events as "terminated" and refuses the
	/// message at once (NotDelivered) until the conference list is subscribed again – what entering the background and the
	/// foreground does. So: resubscribe, then send the same message once more (as the robot and Android, 1. 11. 2026).
	static func retryIfRefused(_ core: Core, _ message: ChatMessage) {
		guard message.state == .NotDelivered, message.chatRoom?.hasCapability(mask: ChatRoom.Capabilities.Encrypted.rawValue) == true else { return }
		Log.warn("[SecureLink Accounts] message refused at once – subscribing to the conversations again, then sending it once more")
		core.enterBackground()
		core.enterForeground()
		DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
			CoreContext.shared.doOnCoreQueue { _ in
				if message.state == .NotDelivered {
					Log.info("[SecureLink Accounts] sending the refused message once more")
					message.send()
				}
			}
		}
	}

	/// the person's own name: the directory leaves everyone out of their own list, so the server sends it in the
	/// profile (my_name, 1. 11. 2026); an account signed in through remote provisioning finds it in the phone-wide section
	static func ownName(_ core: Core?, _ account: Account) -> String {
		if let identity = account.params?.identityAddress, let name = core?.findFriend(address: identity)?.name, !name.isEmpty {
			return name
		}
		let mine = setting(account, "my_name")
		if !mine.isEmpty { return mine }
		guard let config = core?.config, let domain = account.params?.identityAddress?.domain,
			  config.getString(section: section, key: "domain", defaultString: "") == domain else { return "" }
		return config.getString(section: section, key: "my_name", defaultString: "")
	}

	/// more than one server: directories are downloaded by the app (liblinphone cannot pick the right password)
	static func isMultiServer(_ core: Core) -> Bool {
		return core.accountList.count > 1
	}

	/// the account of the server [remote] belongs to (each server knows only its own people), else the default one
	static func accountFor(_ core: Core, _ remote: Address?) -> Account? {
		return core.accountList.first { $0.params?.identityAddress?.domain == remote?.domain } ?? core.defaultAccount
	}

	/// liblinphone leaves no default account when the default one is removed (sign-out, a new invitation of the same
	/// server) and remembers that (default_proxy=-1): Messages then stay empty. The first remaining account takes over.
	static func ensureDefaultAccount(_ core: Core) {
		let current = core.defaultAccount?.params?.identityAddress
		if let current = current, core.accountList.contains(where: { $0.params?.identityAddress?.weakEqual(address2: current) == true }) {
			return
		}
		guard let first = core.accountList.first else { return }
		Log.warn("[SecureLink Accounts] no default account, \(first.params?.identityAddress?.asStringUriOnly() ?? "") takes over")
		core.defaultAccount = first
		DispatchQueue.main.async {
			NotificationCenter.default.post(name: NSNotification.Name("DefaultAccountChanged"), object: nil)
		}
	}

	/// the domain whose people a directory list holds – nil with one server (the directory then replaces everybody)
	static func directoryDomain(_ list: FriendList) -> String? {
		guard let core = list.core, isMultiServer(core), let uri = list.uri, !uri.isEmpty else { return nil }
		return core.accountList.first { directoryURL(core, $0) == uri }?.params?.identityAddress?.domain
	}

	/// the conversations of all accounts, newest first – two servers (two employers) are one list, the name says the company
	static func chatRooms(_ core: Core, filter: String) -> [ChatRoom] {
		return core.accountList.flatMap { $0.filterChatRooms(filter: filter) }.sorted { $0.lastUpdateTime > $1.lastUpdateTime }
	}

	/// a conversation of one of this phone's accounts (Linphone lists only the default account's; with two servers both)
	static func isListed(_ core: Core, _ room: ChatRoom) -> Bool {
		guard let local = room.localAddress else { return false }
		return core.accountList.contains { $0.params?.identityAddress?.weakEqual(address2: local) == true }
	}

	/// the upload server is one for the whole core: before sending, point it at the server of [room]'s account
	static func useUploadServerOf(_ core: Core, _ room: ChatRoom) {
		let url = setting(room.account, "upload_url")
		if !url.isEmpty && core.fileTransferServer != url {
			Log.info("[SecureLink Accounts] attachments now go to \(url)")
			core.fileTransferServer = url
		}
	}

	/// https only: the ATS exception for securelink.cc (our own CA) would also let plain http through. Debug builds also
	/// take http – the lab VM serves its profile and directory on http://10.33.1.111:8080
	private static func secureURL(_ link: String) -> URL? {
		guard let url = URL(string: link) else { return nil }
		#if DEBUG
		if url.scheme == "http" { return url }
		#endif
		return url.scheme == "https" ? url : nil
	}

	/// downloads the profile behind a sign-in link and adds (or, for the same server, replaces) its account
	static func addFromProvisioning(_ link: String, done: @escaping (Bool) -> Void) {
		lastRefusal = nil
		guard let url = secureURL(link) else {
			Log.error("[SecureLink Accounts] not an https link, refused: \(link)")
			done(false)
			return
		}
		session.dataTask(with: URLRequest(url: url, timeoutInterval: 30)) { data, response, error in
			let code = (response as? HTTPURLResponse)?.statusCode ?? 0
			let xml = code == 200 ? data.flatMap { String(data: $0, encoding: .utf8) } : nil
			if xml == nil { Log.error("[SecureLink Accounts] downloading the profile failed: \(code) \(String(describing: error))") }
			CoreContext.shared.doOnCoreQueue { core in
				let added = xml.map { addAccount(core, $0) } ?? false
				DispatchQueue.main.async { done(added) }
			}
		}.resume()
	}

	private static func addAccount(_ core: Core, _ xml: String) -> Bool {
		guard let profile = try? Factory.Instance.createConfigFromString(data: ""), (try? profile.loadFromXmlString(buffer: xml)) != nil,
			  profile.hasSection(section: "proxy_0") != 0 else {
			Log.error("[SecureLink Accounts] the sign-in link brought no account (expired or already used)")
			return false
		}
		let factory = Factory.Instance
		guard let identity = try? factory.createAddress(addr: profile.getString(section: "proxy_0", key: "reg_identity", defaultString: "")),
			  let server = try? factory.createAddress(addr: profile.getString(section: "proxy_0", key: "reg_proxy", defaultString: "")),
			  let username = Optional(profile.getString(section: "auth_info_0", key: "username", defaultString: "")), !username.isEmpty,
			  // another device of the same person (securelink-user device) gets the SHA-256 digest, never the password
			  let password = Optional(profile.getString(section: "auth_info_0", key: "passwd", defaultString: "")),
			  let ha1 = Optional(profile.getString(section: "auth_info_0", key: "ha1", defaultString: "")),
			  !password.isEmpty || !ha1.isEmpty,
			  let newParams = try? core.createAccountParams() else {
			Log.error("[SecureLink Accounts] the profile has an incomplete account")
			return false
		}
		let domain = identity.domain ?? ""

		// SecureLink: each circle's administrator decides whether its phones may also hold other circles
		// (allow_other_circles, Petr 2. 11. 2026). Another circle is refused when this phone already has one and either
		// the new circle or one already here forbids it. A missing value (older servers) allows it.
		let others = core.accountList.filter { $0.params?.identityAddress?.domain != domain }
		if !others.isEmpty {
			core.accountList.forEach { adoptPhoneWideValues(core, $0) }
			let newAllows = profile.getString(section: section, key: "allow_other_circles", defaultString: "1") != "0"
			let forbidding = others.first { setting($0, "allow_other_circles") == "0" }
			if !newAllows || forbidding != nil {
				let who = forbidding.map { setting($0, "org_name") } ?? profile.getString(section: section, key: "org_name", defaultString: domain)
				Log.warn("[SecureLink Accounts] another circle refused: \(who) does not allow other circles on the phone")
				lastRefusal = "SL:" + String(format: NSLocalizedString("securelink_circles_not_allowed", comment: ""), who)
				return false
			}
		}

		// the same person again (a new QR of the same number): updated in place below. Removing and adding it again let
		// the old account's unregister delete the binding the new one had just made – signed in, never rang (Android, 31. 10.)
		let samePerson = core.accountList.first {
			$0.params?.identityAddress?.domain == domain && $0.params?.identityAddress?.username == identity.username
		}
		// another number of the same server (a new invitation): the old login of that server goes, the other server's
		// stays. As a sign-out: unregistered first with its credentials, else the server keeps ringing for the old number
		for old in core.accountList where old.params?.identityAddress?.domain == domain
			&& old.params?.identityAddress?.username != identity.username {
			Log.warn("[SecureLink Accounts] replacing the account \(old.params?.identityAddress?.asStringUriOnly() ?? "")")
			let oldAuth = exactAuthInfo(core, old)
			removeAccount(core, old)
			AccountModel.removeCredentialsAfterUnregister(core: core, account: old, authInfo: oldAuth)
		}

		// the first account came by remote provisioning: its server values are in the phone-wide sections
		let first = core.defaultAccount?.params
		core.accountList.forEach { adoptPhoneWideValues(core, $0) }

		// the same person keeps everything the account has (push, contact parameters…) and only takes the profile's
		// values (as Android). Brand new parameters made liblinphone drop the conversations' device-list subscriptions:
		// every message in an existing conversation failed with "subscription … terminated" until the app was reopened
		let params = samePerson?.params?.clone() ?? newParams

		try? params.setIdentityaddress(newValue: identity)
		try? params.setServeraddress(newValue: server)
		let route = profile.getString(section: "proxy_0", key: "reg_route", defaultString: "")
		if let routeAddress = try? factory.createAddress(addr: route) { try? params.setRoutesaddresses(newValue: [routeAddress]) }
		params.expires = profile.getInt(section: "proxy_0", key: "reg_expires", defaultValue: 3600)
		params.registerEnabled = true
		params.publishEnabled = false
		params.realm = profile.getString(section: "proxy_0", key: "realm", defaultString: domain)
		params.conferenceFactoryUri = profile.getString(section: "proxy_0", key: "conference_factory_uri", defaultString: "")
		params.limeServerUrl = profile.getString(section: "proxy_0", key: "lime_server_url", defaultString: "")
		params.limeAlgo = profile.getString(section: "proxy_0", key: "lime_algo", defaultString: "")
		params.instantMessagingEncryptionMandatory = true
		if samePerson == nil {
			// push as the first account has it (the app sets it up at the first sign-in)
			params.pushNotificationAllowed = first?.pushNotificationAllowed ?? true
			params.remotePushNotificationAllowed = first?.remotePushNotificationAllowed ?? true
			if let push = first?.pushNotificationConfig?.clone() { params.pushNotificationConfig = push }
		}
		if profile.hasSection(section: section) != 0 {
			for key in keys {
				params.addCustomParam(key: paramPrefix + key, value: profile.getString(section: section, key: key, defaultString: ""))
			}
		} else { // a server from before securelink_account (31. 10. 2026): its values from its own profile, never the phone's
			params.addCustomParam(key: paramPrefix + "domain", value: domain)
			params.addCustomParam(key: paramPrefix + "org_name", value: domain)
			params.addCustomParam(key: paramPrefix + "dir_url", value: profile.getString(section: "misc", key: "contacts-vcard-list", defaultString: ""))
			params.addCustomParam(key: paramPrefix + "upload_url", value: profile.getString(section: "misc", key: "file_transfer_server_url", defaultString: ""))
			for key in ["admin_uri", "support_email", "privacy_url", "terms_url", "request_url", "emergency_name", "emergency_phone", "emergency_email"] {
				params.addCustomParam(key: paramPrefix + key, value: profile.getString(section: "app", key: key, defaultString: ""))
			}
		}

		let realm = profile.getString(section: "auth_info_0", key: "realm", defaultString: domain)
		let algorithm = profile.getString(section: "auth_info_0", key: "algorithm", defaultString: "SHA-256")
		guard let auth = try? factory.createAuthInfo(username: username, userid: nil, passwd: password.isEmpty ? nil : password, ha1: password.isEmpty ? ha1 : nil, realm: realm,
													 domain: domain, algorithm: algorithm) else {
			Log.error("[SecureLink Accounts] the account could not be created")
			return false
		}
		if let same = samePerson {
			core.addAuthInfo(info: auth)   // replaces the old password (same user name and domain)
			same.params = params
			core.refreshRegisters()
			Log.info("[SecureLink Accounts] signed in again as \(identity.asStringUriOnly())")
			refreshDirectories(core)
			return true
		}
		guard let account = try? core.createAccount(params: params) else {
			Log.error("[SecureLink Accounts] the account could not be created")
			return false
		}
		core.addAuthInfo(info: auth)
		try? core.addAccount(account: account)
		Log.info("[SecureLink Accounts] added the account \(identity.asStringUriOnly()) of \(setting(account, "org_name"))")
		refreshDirectories(core)
		return true
	}

	/// gives an account from remote provisioning its server values (securelink_account / [app] / [misc] of the phone)
	private static func adoptPhoneWideValues(_ core: Core, _ account: Account) {
		guard setting(account, "domain").isEmpty, let config = core.config, let params = account.params?.clone() else { return }
		let domain = account.params?.identityAddress?.domain ?? ""
		if config.getString(section: section, key: "domain", defaultString: "") == domain {
			for key in keys {
				params.addCustomParam(key: paramPrefix + key, value: config.getString(section: section, key: key, defaultString: ""))
			}
		} else { // a profile from before securelink_account (31. 10. 2026)
			params.addCustomParam(key: paramPrefix + "domain", value: domain)
			params.addCustomParam(key: paramPrefix + "org_name", value: domain)
			params.addCustomParam(key: paramPrefix + "dir_url", value: config.getString(section: "misc", key: "contacts-vcard-list", defaultString: ""))
			params.addCustomParam(key: paramPrefix + "upload_url", value: core.fileTransferServer ?? "")
			for key in ["admin_uri", "support_email", "privacy_url", "terms_url", "request_url", "emergency_name", "emergency_phone", "emergency_email"] {
				params.addCustomParam(key: paramPrefix + key, value: config.getString(section: "app", key: key, defaultString: ""))
			}
		}
		account.params = params
		// the phone-wide directory list would keep failing with two passwords – the app takes it over
		config.cleanEntry(section: "misc", key: "contacts-vcard-list")
		config.cleanEntry(section: "misc", key: "fetch_contacts_vcard_list_at_startup")
		Log.info("[SecureLink Accounts] the account \(account.params?.identityAddress?.asStringUriOnly() ?? "") keeps its server values itself")
	}

	/// Server directories no signed-in account owns any more go (A2, 7. 11. 2026): after signing out of one of two
	/// circles, or after a server moved (new directory address), the old people stayed – only a list with the same
	/// address was ever replaced. SecureLink's contacts are only these directory lists (vCard4, the address is the
	/// server's directory URL); the iPhone address book is never read or written (ContactsManager.fetchContacts) and
	/// lists of other kinds are never touched. "Sign out and erase everything" removes all of them itself
	/// (AccountModel.logout, wipeAccount). Core queue.
	static func pruneOrphanDirectories(_ core: Core) {
		guard let config = core.config else { return }
		let accounts = core.accountList.map {
			(domain: $0.params?.identityAddress?.domain ?? "", dirUrl: setting($0, "dir_url"))
		}
		let lists = core.friendsLists.filter { $0.type == .VCard4 || $0.type == .CardDAV }
		guard let orphans = orphanDirectories(listUris: lists.map { $0.uri ?? "" }, accounts: accounts,
											  phoneWideDomain: config.getString(section: section, key: "domain", defaultString: ""),
											  phoneWideDir: config.getString(section: section, key: "dir_url", defaultString: ""),
											  vcardList: config.getString(section: "misc", key: "contacts-vcard-list", defaultString: "")) else {
			return
		}
		var removed = false
		for list in lists where orphans.contains(list.uri ?? "") {
			Log.warn("[SecureLink Accounts] directory \(list.displayName ?? "") belongs to no signed-in account – removed")
			removeFriendList(core, list)
			removed = true
		}
		// the phone-wide profile of a circle that left (the first one, signed in by its QR): liblinphone would create and
		// download its directory again at the next start, and nobody may take its values any more
		let vcardList = config.getString(section: "misc", key: "contacts-vcard-list", defaultString: "")
		if !vcardList.isEmpty && orphans.contains(vcardList) {
			config.cleanEntry(section: "misc", key: "contacts-vcard-list")
			config.cleanEntry(section: "misc", key: "fetch_contacts_vcard_list_at_startup")
		}
		let phoneWideDomain = config.getString(section: section, key: "domain", defaultString: "")
		if !phoneWideDomain.isEmpty && !accounts.contains(where: { $0.domain == phoneWideDomain }) {
			Log.warn("[SecureLink Accounts] the phone-wide profile of \(phoneWideDomain) belongs to no signed-in account – removed")
			config.cleanSection(section: section)
		}
		try? config.sync()
		// contacts copied out of directories by builds before 11. 10. 2026 (upstream's temporary list): a server no account
		// signs in to any more has nobody there
		let domains = Set(accounts.map { $0.domain }.filter { !$0.isEmpty })
		if !domains.isEmpty, let copies = core.getFriendListByName(name: ContactsManager.shared.tempRemoteAddressBookFriendList) {
			for friend in copies.friends {
				if let domain = friend.address?.domain, !domains.contains(domain) {
					_ = copies.removeFriend(linphoneFriend: friend)
					removed = true
				}
			}
		}
		if removed {
			MagicSearchSingleton.shared.magicSearch?.resetSearchCache()
			MagicSearchSingleton.shared.searchForContacts()
		}
	}

	/// The addresses among [listUris] (server directory lists) and [vcardList] (liblinphone's phone-wide directory,
	/// misc/contacts-vcard-list) that are no account's directory, nil = decide nothing. An account's directory is its own
	/// value (sl_dir_url); an account from remote provisioning has none and owns the phone-wide profile of its domain and,
	/// alone on the phone, liblinphone's vCard list. No account, or an account whose directory is not known at all: nothing is removed –
	/// better a stale person for a while than a missing directory. A list without an address is never removed.
	static func orphanDirectories(listUris: [String], accounts: [(domain: String, dirUrl: String)],
								  phoneWideDomain: String, phoneWideDir: String, vcardList: String) -> Set<String>? {
		guard !accounts.isEmpty else { return nil }
		var owned = Set<String>()
		for account in accounts {
			// an account's own value is the truth (every account the app added, and every account once a second circle
			// came); only an account from remote provisioning has none – the phone-wide values are then its own
			var known = [account.dirUrl]
			if account.dirUrl.isEmpty {
				if !phoneWideDomain.isEmpty && phoneWideDomain == account.domain { known.append(phoneWideDir) }
				if accounts.count == 1 { known.append(vcardList) }
			}
			known = known.filter { !$0.isEmpty }
			if known.isEmpty {
				Log.warn("[SecureLink Accounts] the directory of an account on \(account.domain) is unknown – no clean-up")
				return nil
			}
			owned.formUnion(known)
		}
		return Set((listUris + [vcardList]).filter { !$0.isEmpty && !owned.contains($0) })
	}

	/// downloads every server's directory with that account's own login and puts it into the account's contact list
	static func refreshDirectories(_ core: Core) {
		pruneOrphanDirectories(core)
		for account in core.accountList {
			let link = directoryURL(core, account)
			let who = account.params?.identityAddress?.asStringUriOnly() ?? ""
			guard !link.isEmpty, let url = secureURL(link), let auth = ownAuthInfo(core, account) else {
				Log.error("[SecureLink Accounts] \(who): no directory address or no login – its people cannot be loaded")
				continue
			}
			let user = auth.username ?? ""
			let ha1 = (auth.algorithm ?? "").uppercased() == "SHA-256" ? (auth.ha1 ?? "") : ""
			let password = auth.password ?? ""
			let company = setting(account, "org_name")
			let name = company.isEmpty ? (account.params?.identityAddress?.domain ?? "") : company
			getWithDigest(url: url, user: user, storedHa1: ha1, password: password, authorization: nil) { body in
				guard let body = body else {
					Log.error("[SecureLink Accounts] directory of \(name) (\(who)) was not loaded – its people stay as they were")
					return
				}
				CoreContext.shared.doOnCoreQueue { core in fillDirectory(core, link, name, body) }
			}
		}
	}

	/// "Block and wipe" (v2, 1. 11. 2026, as Android): the server refused this account's sign-in. Ask the server (/wipe next
	/// to the directory, with the account's own login – a blocked account may still ask there) whether the administrator
	/// wants the phone wiped. Only an explicit "wipe" answer counts: a plain block, a new invitation or a server fault never
	/// deletes anything. [done] gets true on the core queue when the account and its data are gone.
	static func wipeIfAsked(_ core: Core, _ account: Account, done: @escaping (Bool) -> Void) {
		var dir = setting(account, "dir_url")
		if dir.isEmpty { dir = core.config?.getString(section: "misc", key: "contacts-vcard-list", defaultString: "") ?? "" }
		guard dir.hasSuffix("/dir"), let url = secureURL(String(dir.dropLast(4)) + "/wipe"), let auth = ownAuthInfo(core, account) else {
			done(false)
			return
		}
		let identity = account.params?.identityAddress?.asStringUriOnly() ?? ""
		let user = auth.username ?? ""
		let ha1 = (auth.algorithm ?? "").uppercased() == "SHA-256" ? (auth.ha1 ?? "") : ""
		let password = auth.password ?? ""
		getWithDigest(url: url, user: user, storedHa1: ha1, password: password, authorization: nil) { body in
			CoreContext.shared.doOnCoreQueue { core in
				let answer = body?.trimmingCharacters(in: .whitespacesAndNewlines)
				guard answer == "wipe",
					  let current = core.accountList.first(where: { $0.params?.identityAddress?.asStringUriOnly() == identity }) else {
					done(false)
					return
				}
				Log.warn("[SecureLink Accounts] the administrator blocked \(identity) to be wiped – deleting the account and its data")
				if core.accountList.count <= 1 {
					// the last circle: everything goes, as with the emergency PIN – files, logs, settings, PIN; the app looks
					// freshly installed (Petr 7. 11. 2026: a lost or stolen phone must keep nothing)
					EmergencyWipe.run { CoreContext.shared.doOnCoreQueue { _ in done(true) } }
					return
				}
				wipeAccount(core, current)
				done(true)
			}
		}
	}

	/// The account, its conversations, call logs and directory go; the last account takes the rest along (as "sign out
	/// and delete everything" in AccountModel.logout). Blocked: no unregister will come, so the credentials go at once.
	static func wipeAccount(_ core: Core, _ account: Account) {
		let wasLastAccount = core.accountList.count <= 1
		let authInfo = exactAuthInfo(core, account)
		let directory = setting(account, "dir_url")
		removeAccount(core, account)
		if let authInfo = authInfo { core.removeAuthInfo(info: authInfo) }
		if !directory.isEmpty {
			for list in core.friendsLists where list.uri == directory { removeFriendList(core, list) }
		}
		if wasLastAccount {
			core.clearAllAuthInfo()
			SecureLinkAdmin.scheduleZrtpCacheWipe(core)
			// nothing is left to protect, and the next owner of the phone must not meet somebody else's PIN (A1, 7. 11. 2026)
			SecureLinkPin.disable()
			if let cfg = core.config {
				cfg.cleanEntry(section: "misc", key: "contacts-vcard-list")
				cfg.cleanEntry(section: "misc", key: "fetch_contacts_vcard_list_at_startup")
				cfg.cleanSection(section: ContactsManager.rememberedNamesSection)
			}
			forgetServer(core)
			core.friendsLists.forEach { list in
				if list.type == .VCard4 || list.type == .CardDAV {
					removeFriendList(core, list)
				} else {
					list.friends.forEach { _ = list.removeFriend(linphoneFriend: $0) }
				}
			}
			MagicSearchSingleton.shared.magicSearch?.resetSearchCache()
			MagicSearchSingleton.shared.searchForContacts()
		} else {
			pruneOrphanDirectories(core)   // at once, not with the next directory download (A2)
			ContactsManager.shared.refreshCardDavContacts()
		}
		SharedMainViewModel.shared.updateUnreadMessagesCount()
		SharedMainViewModel.shared.updateMissedCallsCount()
	}

	/// The last circle is gone (signed out and erased, or wiped by its administrator): the phone keeps no trace of the
	/// server it used – its addresses (uploads, LIME, administrator, policies, requests), the emergency contact, the
	/// blocked people and deletion requests. App settings ([app] team_id, behaviour) and a scheduled ZRTP cache wipe
	/// stay. Seen on the simulator 7. 11. 2026: test.securelink.cc left in linphonerc after "Sign out and erase everything".
	/// Core queue.
	static func forgetServer(_ core: Core) {
		guard let cfg = core.config else { return }
		cfg.cleanSection(section: section)
		for key in ["admin_uri", "support_email", "privacy_url", "terms_url", "request_url", "allow_other_circles",
					"emergency_name", "emergency_phone", "emergency_email"] {
			cfg.cleanEntry(section: "app", key: key)
		}
		for key in ["file_transfer_server_url", "contacts-vcard-list", "fetch_contacts_vcard_list_at_startup", "config-uri"] {
			cfg.cleanEntry(section: "misc", key: key)
		}
		cfg.cleanEntry(section: "lime", key: "lime_server_url")
		for key in cfg.getKeysNamesList(section: "securelink") where key.hasPrefix("deletion_requested_") || key == "blocked_uris" {
			cfg.cleanEntry(section: "securelink", key: key)
		}
		try? cfg.sync()
		Log.info("[SecureLink Accounts] last circle gone – the server's addresses removed from the configuration")
	}

	/// the circle's name for the person: the server's org_name, else the domain
	static func circleName(_ core: Core, _ account: Account) -> String {
		let own = setting(account, "org_name")
		if !own.isEmpty { return own }
		let domain = account.params?.identityAddress?.domain ?? ""
		if let config = core.config, config.getString(section: section, key: "domain", defaultString: "") == domain {
			let phoneWide = config.getString(section: section, key: "org_name", defaultString: "")
			if !phoneWide.isEmpty { return phoneWide }
		}
		return domain
	}

	/// "This phone was wiped" – told once, above whatever screen the app switched to (the assistant when no account is left).
	/// It names the circle and says when the other circles go on: "this phone was wiped" read as the whole phone, while
	/// only one of two circles had gone (B3, Petr 5. 11. 2026)
	static func showWipedNotice(circle: String, othersRemain: Bool) {
		let title: String, message: String
		if circle.isEmpty {
			title = NSLocalizedString("securelink_wiped_title", comment: "")
			message = NSLocalizedString("securelink_wiped_message", comment: "")
		} else if othersRemain {
			title = String(format: NSLocalizedString("securelink_wiped_circle_title", comment: ""), circle)
			message = String(format: NSLocalizedString("securelink_wiped_circle_message", comment: ""), circle)
		} else {
			title = NSLocalizedString("securelink_wiped_title", comment: "")
			message = String(format: NSLocalizedString("securelink_wiped_last_message", comment: ""), circle)
		}
		let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
		alert.addAction(UIAlertAction(title: NSLocalizedString("securelink_signed_out_ok", comment: ""), style: .default))
		// the view switch may still be on its way – present once it has settled
		DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
			UIApplication.getTopMostViewController()?.present(alert, animated: true)
		}
	}

	private static func fillDirectory(_ core: Core, _ link: String, _ name: String, _ vcards: String) {
		// a new list each time: the list liblinphone made from the first profile does not let its friends go one by one
		for old in core.friendsLists where old.uri == link { removeFriendList(core, old) }
		guard let list = try? core.createFriendList() else { return }
		list.displayName = name
		list.uri = link
		list.type = .VCard4
		core.addFriendList(list: list)
		let count = vcards.isEmpty ? 0 : list.importFriendsFromVcard4Buffer(vcardBuffer: vcards)
		// two employers: the company goes with the name, so a contact, a call, a message and a notification all say it
		if isMultiServer(core) {
			for friend in list.friends {
				friend.edit()
				try? friend.setName(newValue: "\(friend.name ?? "") · \(name)")
				friend.done()
			}
		}
		Log.info("[SecureLink Accounts] directory of \(name): \(count) people")
		ContactsManager.shared.onDirectorySynchronized(list)
	}

	private static func getWithDigest(url: URL, user: String, storedHa1: String, password: String, authorization: String?,
									  done: @escaping (String?) -> Void) {
		var request = URLRequest(url: url, timeoutInterval: 30)
		request.setValue("text/vcard", forHTTPHeaderField: "Accept")
		if let authorization = authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
		session.dataTask(with: request) { data, response, error in
			let http = response as? HTTPURLResponse
			if http?.statusCode == 200 {
				done(data.flatMap { String(data: $0, encoding: .utf8) } ?? "")
				return
			}
			guard authorization == nil, http?.statusCode == 401, let challenge = http?.value(forHTTPHeaderField: "WWW-Authenticate"),
				  let header = digest(challenge: challenge, user: user, storedHa1: storedHa1, password: password, uri: url.path) else {
				Log.warn("[SecureLink Accounts] \(url) answered \(http?.statusCode ?? 0) \(error?.localizedDescription ?? "")")
				done(nil)
				return
			}
			getWithDigest(url: url, user: user, storedHa1: storedHa1, password: password, authorization: header, done: done)
		}.resume()
	}

	/// SecureLink: a GET or POST to the account's own server with its digest login (pairing another device,
	/// SecureLinkLinking): [done] gets the status code (0 = no answer) and the body. Nothing of the request is logged –
	/// its path may carry a pairing id.
	static func sendWithDigest(_ request: URLRequest, user: String, storedHa1: String, password: String,
							   done: @escaping (Int, Data?) -> Void) {
		session.dataTask(with: request) { data, response, error in
			let http = response as? HTTPURLResponse
			let code = http?.statusCode ?? 0
			guard code == 401, request.value(forHTTPHeaderField: "Authorization") == nil, let url = request.url,
				  let challenge = http?.value(forHTTPHeaderField: "WWW-Authenticate"),
				  let header = digest(challenge: challenge, user: user, storedHa1: storedHa1, password: password, uri: url.path,
									  method: request.httpMethod ?? "GET") else {
				if code == 0 { Log.warn("[SecureLink Accounts] no answer: \(error?.localizedDescription ?? "")") }
				done(code, data)
				return
			}
			var signed = request
			signed.setValue(header, forHTTPHeaderField: "Authorization")
			sendWithDigest(signed, user: user, storedHa1: storedHa1, password: password, done: done)
		}.resume()
	}

	/// RFC 7616 digest (SHA-256, qop=auth) for a GET (or a POST, pairing) – the server is /opt/securelink/www/sl-auth.php
	private static func digest(challenge: String, user: String, storedHa1: String, password: String, uri: String,
							   method: String = "GET") -> String? {
		var fields: [String: String] = [:]
		let pattern = try? NSRegularExpression(pattern: "(\\w+)=\"?([^\",]*)\"?")
		for m in pattern?.matches(in: challenge, range: NSRange(challenge.startIndex..., in: challenge)) ?? [] {
			if let k = Swift.Range(m.range(at: 1), in: challenge), let v = Swift.Range(m.range(at: 2), in: challenge) {
				fields[String(challenge[k])] = String(challenge[v])
			}
		}
		let realm = fields["realm"] ?? "", nonce = fields["nonce"] ?? "", opaque = fields["opaque"] ?? ""
		let ha1 = !storedHa1.isEmpty ? storedHa1 : (password.isEmpty ? "" : sha256("\(user):\(realm):\(password)"))
		guard !ha1.isEmpty, !nonce.isEmpty else { return nil }
		let cnonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
		let nc = "00000001"
		let response = sha256("\(ha1):\(nonce):\(nc):\(cnonce):auth:" + sha256("\(method):\(uri)"))
		return "Digest username=\"\(user)\", realm=\"\(realm)\", nonce=\"\(nonce)\", uri=\"\(uri)\", "
			+ "algorithm=SHA-256, qop=auth, nc=\(nc), cnonce=\"\(cnonce)\", response=\"\(response)\", opaque=\"\(opaque)\""
	}

	private static func sha256(_ text: String) -> String {
		return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
	}

	// our CA (as liblinphone with sip/root_ca) and the system ones (install pages, Let's Encrypt)
	private static let session = URLSession(configuration: .ephemeral, delegate: TrustOurCA(), delegateQueue: nil)

	private final class TrustOurCA: NSObject, URLSessionDelegate {
		private lazy var anchors: [SecCertificate] = {
			guard let path = Bundle.main.path(forResource: "securelink-ca.pem", ofType: nil),
				  let pem = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
			return pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block in
				let base64 = block.components(separatedBy: "-----END CERTIFICATE-----")[0]
					.components(separatedBy: .whitespacesAndNewlines).joined()
				return Data(base64Encoded: base64).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
			}
		}()

		func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
						completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
			guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
				  let trust = challenge.protectionSpace.serverTrust else {
				completionHandler(.performDefaultHandling, nil)
				return
			}
			SecTrustSetAnchorCertificates(trust, anchors as CFArray)
			SecTrustSetAnchorCertificatesOnly(trust, false)
			var failure: CFError?
			if SecTrustEvaluateWithError(trust, &failure) {
				completionHandler(.useCredential, URLCredential(trust: trust))
			} else {
				Log.error("[SecureLink Accounts] \(challenge.protectionSpace.host) not trusted (\(anchors.count) anchors): \(String(describing: failure))")
				completionHandler(.cancelAuthenticationChallenge, nil)
			}
		}
	}
}
