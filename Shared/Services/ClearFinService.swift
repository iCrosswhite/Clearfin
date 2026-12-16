//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Defaults
import FactoryKit
import Foundation
import UIKit

/// Single source of truth for talking to the ClearFin companion server
/// (the Flask app running on the Raspberry Pi alongside Jellyfin).
///
/// DECISION (2026-08): this type exists because the base URL and the
/// segment/prepare request+decode logic had been copy-pasted into both
/// `MediaSegmentObserver` and `MediaPlayerProxy+AVPlayer`. Adding offline
/// downloads would have made a third copy of a hardcoded LAN IP, so the
/// logic was consolidated here instead. New ClearFin server calls belong
/// in this file — do not re-inline the URL at call sites.
enum ClearFinService {

    /// The address ClearFin currently talks to, resolved from the named
    /// list in Settings (`ClearFinServerAddress`, edited via
    /// `ClearFinServerSettingsView`).
    ///
    /// DECISION (2026-09): this used to be a single hardcoded LAN address
    /// with a `TODO` to make it configurable — the blocking issue was
    /// reaching the Pi from outside the home network (e.g. over Tailscale),
    /// which needs a second, different address, not just an editable one. A
    /// named list lets the household keep "Home" and "Away" side by side
    /// and switch with a tap instead of retyping an IP. A fresh install
    /// with no saved addresses is seeded once with the old hardcoded
    /// address under the name "Home", so upgrading doesn't silently lose
    /// connectivity — it shows up in Settings already filled in.
    static var baseURLString: String {
        seedLegacyAddressIfNeeded()
        seedTailscaleAddressIfNeeded()

        let addresses = Defaults[.clearFinServerAddresses]

        // When the Jellyfin connection in use is the Tailscale one, the
        // ClearFin server has to be reached the same way — the home address
        // is unreachable from outside. Follows the connection automatically
        // so nobody has to flip Home/Away by hand.
        if let host = Container.shared.currentUserSession()?.server.effectiveServerURL.host,
           host.hasPrefix("100."),
           let tailscale = addresses.first(where: { URL(string: $0.urlString)?.host?.hasPrefix("100.") == true })
        {
            return tailscale.urlString
        }

        if let selectedID = Defaults[.selectedClearFinServerAddressID],
           let selected = addresses.first(where: { $0.id == selectedID })
        {
            return selected.urlString
        }

        return (addresses.first ?? legacyDefaultAddress).urlString
    }

    /// Adds the Tailscale address once, so away-from-home use works without
    /// setup. Remembered, so deleting it in Settings sticks.
    private static func seedTailscaleAddressIfNeeded() {
        let flag = "didSeedTailscaleClearFinAddress"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)

        var addresses = Defaults[.clearFinServerAddresses]
        guard !addresses.contains(where: { URL(string: $0.urlString)?.host?.hasPrefix("100.") == true }) else { return }

        addresses.append(ClearFinServerAddress(name: "Tailscale", urlString: "http://\(ServerState.tailscaleHost):8099"))
        Defaults[.clearFinServerAddresses] = addresses
    }

    /// The address ClearFin talked to before Settings existed. Kept only as
    /// the seed for `seedLegacyAddressIfNeeded()` and the last-resort
    /// fallback if the saved list is somehow empty and can't be seeded.
    private static let legacyDefaultAddress = ClearFinServerAddress(
        name: "Home",
        urlString: "http://10.0.4.71:8099"
    )

    /// Populates the saved address list with `legacyDefaultAddress` the
    /// first time this runs on an install that has none — either a fresh
    /// install or an upgrade from before this setting existed. Idempotent:
    /// once the user has added or removed anything, the list is no longer
    /// empty and this is a no-op forever after, even if they later delete
    /// every address on purpose.
    private static func seedLegacyAddressIfNeeded() {
        guard Defaults[.clearFinServerAddresses].isEmpty else { return }

        let seeded = legacyDefaultAddress
        Defaults[.clearFinServerAddresses] = [seeded]
        Defaults[.selectedClearFinServerAddressID] = seeded.id
    }

    /// Preparing a filtered copy is a stream-copy remux (no video
    /// re-encode), so it's fast relative to its size — but a full movie on
    /// Pi-class hardware takes several minutes. The server sends nothing
    /// until the build finishes, so this is effectively the total wait.
    ///
    /// CORRECTION (2026-10): was 120s, which gave up on a real movie
    /// (Ant-Man) while the server was still happily building it. The server
    /// serializes builds per item, so a retry just joins the same build.
    private static let prepareTimeout: TimeInterval = 1800

    /// Segment lookups gate user-facing UI (the filtered/original prompt),
    /// so they must fail fast rather than hang the interface.
    private static let segmentsTimeout: TimeInterval = 10

    // MARK: - Models

    /// A single flagged region of an item.
    ///
    /// ClearFin convention, set by the web admin interface:
    ///   - `Commercial` → **mute** (audio silenced, video keeps playing)
    ///   - anything else → **skip** (jump past it)
    struct Segment: Decodable, Sendable {

        let startTicks: Int64
        let endTicks: Int64
        let type: String

        enum CodingKeys: String, CodingKey {
            case startTicks = "StartTicks"
            case endTicks = "EndTicks"
            case type = "Type"
        }

        var startSeconds: Double {
            Double(startTicks) / 10_000_000
        }

        var endSeconds: Double {
            Double(endTicks) / 10_000_000
        }

        var startDuration: Duration {
            .seconds(startSeconds)
        }

        var endDuration: Duration {
            .seconds(endSeconds)
        }

        var isMute: Bool {
            type == "Commercial"
        }
    }

    private struct SegmentResponse: Decodable, Sendable {

        let items: [Segment]

        enum CodingKeys: String, CodingKey {
            case items = "Items"
        }
    }

    private struct PrepareResponse: Decodable, Sendable {
        let filtered: Bool
        let url: String?
        let error: String?
    }

    /// Outcome of asking the server for a filtered copy.
    enum PrepareResult {

        /// A filtered copy exists and can be played/downloaded from this URL.
        case filtered(URL)

        /// This item has nothing flagged, so there is no filtered copy to
        /// make — the original is already "clean" and should be used as-is.
        case noSegmentsToFilter
    }

    /// Why a filtered copy could not be produced.
    ///
    /// Each case carries a plain-English `reason` phrase intended to be
    /// shown directly to a non-technical user, e.g.
    /// "Filtered copy can't download: <reason>".
    enum PrepareError: LocalizedError, Equatable {

        case serverUnreachable
        case timedOut
        case sourceFileMissing
        case buildFailed(String)
        case badResponse

        var reason: String {
            switch self {
            case .serverUnreachable:
                "the Clearfin server can't be reached. Make sure you're connected to your home network."
            case .timedOut:
                "the Clearfin server took too long to prepare it. It may still be working — try again in a few minutes."
            case .sourceFileMissing:
                "the Clearfin server couldn't find this movie's file."
            case let .buildFailed(detail):
                "the Clearfin server couldn't build the filtered copy (\(detail))."
            case .badResponse:
                "the Clearfin server sent back something unexpected."
            }
        }

        var errorDescription: String? {
            "Filtered copy can't download: \(reason)"
        }
    }

    // MARK: - Requests

    /// Fetches the flagged segments for an item.
    ///
    /// Returns an empty array both when the item genuinely has no segments
    /// and when the server can't be reached — callers that need to
    /// distinguish "nothing flagged" from "couldn't ask" must use
    /// `prepareFilteredCopy` instead, which throws.
    // MARK: - Parent controls

    /// The identity this device has to Jellyfin and to ClearFin.
    static var deviceID: String {
        "\(UIDevice.platform)_\(UIDevice.vendorUUIDString)"
    }

    struct LockStatus: Decodable, Sendable {
        let locked: Bool
        let message: String?
    }

    /// Whether a parent has locked this device. nil when the server can't be
    /// reached, so the caller can keep what it last knew rather than guess.
    static func lockStatus() async -> LockStatus? {
        guard var components = URLComponents(string: "\(baseURLString)/api/control/lock") else { return nil }
        components.queryItems = [URLQueryItem(name: "device", value: deviceID)]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 6

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(LockStatus.self, from: data)
    }

    /// Tells the server which version of a movie this device just started
    /// ("filtered" or the original), so a parent's screen can follow the file
    /// that is really playing. Failure is harmless.
    static func reportPlayMode(itemID: String?, filtered: Bool) async {
        guard let itemID, itemID.isNotEmpty, let url = URL(string: "\(baseURLString)/api/control/mode") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["Device": deviceID, "Item": itemID, "Mode": filtered ? "filtered" : "original"]
        )
        _ = try? await URLSession.shared.data(for: request)
    }

    /// One freeze of the picture mid-movie, for the server's stall log.
    static func reportStall(itemID: String, position: Double, seconds: Double, ahead: Double, mode: String, detail: String = "") async {
        guard let url = URL(string: "\(baseURLString)/api/control/stall") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "Device": deviceID, "Item": itemID, "Position": position,
            "Seconds": seconds, "Ahead": ahead, "Mode": mode, "Detail": detail,
        ])
        _ = try? await URLSession.shared.data(for: request)
    }

    /// Flags a spot in a movie to come back to on the web page. Administrator only.
    static func flagSpot(itemID: String, position: Double, deviceID: String, accessToken: String) async -> Bool {
        guard let url = URL(string: "\(baseURLString)/api/flags") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(accessToken, forHTTPHeaderField: "X-Emby-Token")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["Item": itemID, "Position": position, "Device": deviceID]
        )
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Flags whatever is playing right now (the server works out which movie
    /// and how far in). Returns a sentence to show the person.
    static func flagNow() async -> String {
        guard let url = URL(string: "\(baseURLString)/api/flags/now") else { return "Clearfin isn't set up yet." }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let flagged = object["flagged"] as? [[String: Any]]
        else { return "The flag didn't go through. Is the server reachable?" }

        guard flagged.isNotEmpty else { return "Nothing is playing right now." }

        return flagged.compactMap { entry -> String? in
            guard let name = entry["name"] as? String, let position = entry["position"] as? Double else { return nil }
            let total = Int(position)
            let clock = total >= 3600
                ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
                : String(format: "%d:%02d", total / 60, total % 60)
            return "Flagged \(name) at \(clock)"
        }
        .joined(separator: ". ")
    }

    struct PlayTimeline: Decodable, Sendable {

        let mode: String
        /// Stretches of the original (seconds) that the filtered copy leaves out.
        let removed: [[Double]]

        enum CodingKeys: String, CodingKey {
            case mode = "Mode"
            case removed = "Removed"
        }
    }

    /// Which version a device is playing and what it leaves out. Administrator only.
    static func playTimeline(deviceID: String, itemID: String, accessToken: String) async -> PlayTimeline? {
        guard var components = URLComponents(string: "\(baseURLString)/api/control/timeline") else { return nil }
        components.queryItems = [URLQueryItem(name: "device", value: deviceID), URLQueryItem(name: "item", value: itemID)]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(accessToken, forHTTPHeaderField: "X-Emby-Token")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(PlayTimeline.self, from: data)
    }

    struct KnownDevice: Decodable, Sendable, Identifiable {

        let id: String
        let lastUser: String?
        let lastActivity: Double
        let name: String

        enum CodingKeys: String, CodingKey {
            case id = "Id"
            case lastUser = "LastUser"
            case lastActivity = "LastActivity"
            case name = "Name"
        }
    }

    private struct KnownDevicesResponse: Decodable {

        let items: [KnownDevice]

        enum CodingKeys: String, CodingKey {
            case items = "Items"
        }
    }

    /// The Apple TVs the server has seen lately, with the names a parent gave them.
    static func knownDevices() async -> [KnownDevice] {
        guard let url = URL(string: "\(baseURLString)/api/devices") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(KnownDevicesResponse.self, from: data)
        else { return [] }
        return decoded.items
    }

    private struct LockListResponse: Decodable {

        struct Entry: Decodable {
            let id: String
            let message: String

            enum CodingKeys: String, CodingKey {
                case id = "Id"
                case message = "Message"
            }
        }

        let items: [Entry]

        enum CodingKeys: String, CodingKey {
            case items = "Items"
        }
    }

    /// Every device currently locked, as [device id: message]. Administrator only.
    static func lockedDevices(accessToken: String) async -> [String: String] {
        guard let url = URL(string: "\(baseURLString)/api/control/locks") else { return [:] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(accessToken, forHTTPHeaderField: "X-Emby-Token")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(LockListResponse.self, from: data)
        else { return [:] }
        return Dictionary(decoded.items.map { ($0.id, $0.message) }, uniquingKeysWith: { first, _ in first })
    }

    /// Locks or unlocks a device ("*" is every device). Administrator only.
    @discardableResult
    static func setLock(deviceID: String, locked: Bool, message: String, accessToken: String) async -> Bool {
        guard let url = URL(string: "\(baseURLString)/api/control/lock") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 10
        request.setValue(accessToken, forHTTPHeaderField: "X-Emby-Token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["Id": deviceID, "Locked": locked, "Message": message])

        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 204
    }

    /// A stretch the viewer can jump over with a "Skip Intro" or "Skip
    /// Credits" button. Only an offer: nothing is cut or muted.
    struct SkipOffer: Decodable, Sendable, Equatable {

        let id: String
        let kind: String
        let startTicks: Int64
        let endTicks: Int64
        let note: String?

        enum CodingKeys: String, CodingKey {
            case id = "Id"
            case kind = "Kind"
            case startTicks = "StartTicks"
            case endTicks = "EndTicks"
            case note = "Note"
        }

        var startSeconds: Double {
            Double(startTicks) / 10_000_000
        }

        var endSeconds: Double {
            Double(endTicks) / 10_000_000
        }

        /// The words on the button.
        var title: String {
            switch kind {
            case "credits": "Skip Credits"
            default: note?.lowercased().contains("opening") == true ? "Skip Opening Credits" : "Skip Intro"
            }
        }
    }

    private struct SkipOfferResponse: Decodable, Sendable {

        let items: [SkipOffer]

        enum CodingKeys: String, CodingKey {
            case items = "Items"
        }
    }

    /// The skip buttons on offer for an item. Empty when there are none or
    /// the server can't be reached; playback never waits on this.
    static func skipOffers(itemID: String?) async -> [SkipOffer] {
        guard let itemID, itemID.isNotEmpty,
              let url = URL(string: "\(baseURLString)/api/skip-offers/\(itemID)")
        else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = segmentsTimeout

        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(SkipOfferResponse.self, from: data)
        else { return [] }

        return decoded.items.sorted { $0.startTicks < $1.startTicks }
    }

    static func segments(itemID: String?) async -> [Segment] {
        guard let itemID, itemID.isNotEmpty,
              let url = URL(string: "\(baseURLString)/api/segments/\(itemID)")
        else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = segmentsTimeout

        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(SegmentResponse.self, from: data)
        else { return [] }

        return decoded.items.sorted { $0.startTicks < $1.startTicks }
    }

    /// How far along a filtered build is, for showing a progress bar while
    /// `prepareFilteredCopy` blocks.
    struct BuildProgress: Equatable, Sendable {
        let percent: Int
        let label: String

        /// Replaces the usual "please wait while your filtered movie loads"
        /// heading (used for the "ready in N minutes" wait).
        var title: String?

        /// Offers a way to stop waiting and play anyway.
        var canStartNow = false
    }

    private struct ProgressResponse: Decodable, Sendable {
        let building: Bool
        let percent: Int?
        let label: String?
    }

    /// Polls the current build progress for an item.
    ///
    /// Purely informational — returns nil when nothing is building or the
    /// server can't be reached. Never used to decide whether playback can
    /// proceed; that stays with `prepareFilteredCopy`.
    static func buildProgress(itemID: String) async -> BuildProgress? {
        guard let url = URL(string: "\(baseURLString)/api/prepare/\(itemID)/progress") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = segmentsTimeout

        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(ProgressResponse.self, from: data),
              decoded.building
        else { return nil }

        return BuildProgress(
            percent: decoded.percent ?? 0,
            label: decoded.label ?? ""
        )
    }

    /// Whether this item has anything flagged, throwing rather than
    /// guessing when the server can't be asked.
    ///
    /// `segments` returns an empty array for both "nothing flagged" and
    /// "couldn't reach the server", which is fine for playback (it just
    /// means no enforcement) but dangerous for downloads: it would look
    /// identical to a clean item and silently produce an unfiltered
    /// download. Callers that must not make that mistake use this instead.
    static func hasSegments(itemID: String) async throws -> Bool {
        guard let url = URL(string: "\(baseURLString)/api/segments/\(itemID)") else {
            throw PrepareError.badResponse
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = segmentsTimeout

        let data: Data

        do {
            (data, _) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw PrepareError.timedOut
        } catch {
            throw PrepareError.serverUnreachable
        }

        guard let decoded = try? JSONDecoder().decode(SegmentResponse.self, from: data) else {
            throw PrepareError.badResponse
        }

        return decoded.items.isNotEmpty
    }

    /// Asks the server to build (or return from cache) a filtered copy of
    /// this item with flagged regions already cut/muted.
    ///
    /// Unlike `segments`, this throws on failure rather than returning a
    /// silent empty result. Offline downloads depend on being able to tell
    /// the user *why* a clean copy couldn't be produced — silently handing
    /// back an unfiltered movie is exactly the failure mode this feature
    /// exists to prevent.
    static func prepareFilteredCopy(
        itemID: String,
        fetch: ((URLRequest) async throws -> Data)? = nil
    ) async throws -> PrepareResult {
        guard let url = URL(string: "\(baseURLString)/api/prepare/\(itemID)") else {
            throw PrepareError.badResponse
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = prepareTimeout

        let data: Data

        do {
            if let fetch {
                data = try await fetch(request)
            } else {
                (data, _) = try await URLSession.shared.data(for: request)
            }
        } catch let error as URLError {
            switch error.code {
            case .timedOut:
                throw PrepareError.timedOut
            default:
                throw PrepareError.serverUnreachable
            }
        } catch {
            throw PrepareError.serverUnreachable
        }

        guard let decoded = try? JSONDecoder().decode(PrepareResponse.self, from: data) else {
            throw PrepareError.badResponse
        }

        if let serverError = decoded.error {
            if serverError.localizedCaseInsensitiveContains("source not found") {
                throw PrepareError.sourceFileMissing
            }

            throw PrepareError.buildFailed(serverError)
        }

        guard decoded.filtered else {
            // No error and not filtered means the server found nothing
            // flagged for this item.
            return .noSegmentsToFilter
        }

        guard let path = decoded.url,
              let filteredURL = URL(string: "\(baseURLString)\(path)")
        else {
            throw PrepareError.badResponse
        }

        return .filtered(filteredURL)
    }
}
