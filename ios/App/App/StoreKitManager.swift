import Foundation
import StoreKit

/// StoreKit 2 counterpart of the Android shell's Billing bridge (Play Billing).
/// Product: pro_unlock ($0.99, non-consumable) — The Inner Law Pro
/// (voice picker, playback rate/pitch, custom playlists). State is reported through
/// the exact `__onBilling` JSON contract the shipped web core consumes:
///   {"owned": <bool>, "status": ..., "price": "...", "debug": "..."}
/// status mirrors the Android values: unknown / connecting / ready /
/// unavailable. Every entry point is guarded — billing can never crash the
/// app, and any failure degrades to the honest "unavailable" state.
final class StoreKitManager {
    static let productIDs = ["innerlaw_pro_unlock"]

    var onState: ((String) -> Void)?
    var onToast: ((String) -> Void)?

    private(set) var status = "unknown"
    private var debug = ""
    private var products: [String: Product] = [:]
    private var price = ""
    private var owned = false
    private var updatesTask: Task<Void, Never>?

    init() {
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                if case .verified(let tx) = result {
                    await tx.finish()
                }
                await self.refreshEntitlements(push: true)
            }
        }
    }

    deinit { updatesTask?.cancel() }

    func stateJSON() -> String {
        let obj: [String: Any] = [
            "owned": owned,
            "status": status,
            "price": price,
            "debug": debug
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else {
            return "{\"owned\":false,\"status\":\"unavailable\",\"price\":\"\",\"debug\":\"json\"}"
        }
        return s
    }

    private func push() {
        let s = stateJSON()
        DispatchQueue.main.async { [weak self] in self?.onState?(s) }
    }

    func refresh() {
        status = "connecting"
        push()
        Task { [weak self] in
            guard let self else { return }
            do {
                let loaded = try await Product.products(for: StoreKitManager.productIDs)
                self.products = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
                self.price = loaded.first?.displayPrice ?? ""
                if loaded.isEmpty {
                    self.status = "unavailable"
                    self.debug = "products-not-found"
                } else {
                    self.status = "ready"
                    self.debug = ""
                }
            } catch {
                self.status = "unavailable"
                self.debug = "pd-ex"
            }
            self.push()
            await self.refreshEntitlements(push: true)
        }
    }

    func restore() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await AppStore.sync()
            } catch {
                self.debug = "restore-ex"
            }
            await self.refreshEntitlements(push: true)
            if self.owned {
                self.onToast?("Pro restored — welcome back!")
            }
        }
    }

    private func refreshEntitlements(push shouldPush: Bool) async {
        var current = false
        for await result in Transaction.currentEntitlements {
            guard case .verified(let tx) = result else { continue }
            guard StoreKitManager.productIDs.contains(tx.productID) else { continue }
            if tx.revocationDate != nil { continue }
            current = true
        }
        owned = current
        if shouldPush { self.push() }
    }

    func buy() {
        let productID = StoreKitManager.productIDs[0]
        if owned { push(); return }
        guard let product = products[productID] else {
            refresh()
            onToast?("Connecting to the App Store…")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await product.purchase()
                switch result {
                case .success(let verification):
                    if case .verified(let tx) = verification {
                        let wasOwned = self.owned
                        await tx.finish()
                        await self.refreshEntitlements(push: false)
                        if !wasOwned && self.owned {
                            self.onToast?("The Inner Law Pro is active — thank you!")
                        }
                    } else {
                        self.debug = "unverified"
                    }
                case .userCancelled:
                    self.debug = "canceled"
                case .pending:
                    self.debug = "pending"
                @unknown default:
                    self.debug = "purchase-unknown"
                }
            } catch {
                self.status = self.products.isEmpty ? "unavailable" : self.status
                self.debug = "buy-ex"
            }
            self.push()
        }
    }
}
