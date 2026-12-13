import Foundation
import UIKit
import WebKit
import Capacitor
import AVFoundation

/// InnerLawBridgePlugin — iOS counterpart of the Android shell's native
/// surface for The Inner Law: `BillingBridge` (Play Billing) +
/// `AndroidBridge` (saveTextFile / saveBlob / setSubScreen) + `TtsBridge`
/// (Android TextToSpeech for Listen mode). A document-start user script
/// defines all three objects with the exact JS-facing names/signatures the
/// shipped web core calls; StoreKit 2 (product innerlaw_pro_unlock, $0.99
/// non-consumable) backs billing, and state is pushed through
/// `window.__onBilling` as a JSON string in the Android shape:
///   {"owned": <bool>, "status": ..., "price": "...", "debug": "..."}
/// TTS is backed by AVSpeechSynthesizer: speak(text, rate, pitch, voice)
/// mirrors the Android engine call (QUEUE_FLUSH semantics — a new speak
/// replaces the current utterance), utterance completion is pushed through
/// `window.__onTtsDone` for Listen-mode auto-advance, and getVoices()
/// returns the cached JSON string ([{"name","lang"}]) synchronously,
/// exactly like the Android bridge. The core's speechSynthesis path stays
/// as its own fallback and is untouched.
/// Blob-anchor downloads (the core's backup-export fallback path) are
/// intercepted exactly like the Android shell's BLOB_SHIM and routed to
/// the share sheet via saveBlob. Safe-area insets are pushed through
/// `window.__setInsets`, mirroring the Android shell's CSS-var transport.
/// The core has NO notification/reminder surface (Android build declares
/// no notifications), so none is provided here.
/// The core's promo-code entry is cut from the iOS copy (Jim's 2026-12-02
/// ruling: promo-code entry never ships on iOS), so the promo grant path
/// has no writer on this platform.
@objc(InnerLawBridgePlugin)
public class InnerLawBridgePlugin: CAPPlugin, CAPBridgedPlugin, AVSpeechSynthesizerDelegate {

    public let identifier = "InnerLawBridgePlugin"
    public let jsName = "InnerLawBridge"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "billingBuy", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "billingRestore", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "billingRefresh", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "saveTextFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "saveBlob", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openExternal", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "ttsSpeak", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "ttsStop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "ttsRefreshVoices", returnType: CAPPluginReturnPromise)
    ]

    private static let shimJS = #"""
(function(){
  if (window.BillingBridge) return;
  function plugin(){ return window.Capacitor && window.Capacitor.Plugins && window.Capacitor.Plugins.InnerLawBridge; }
  function callNative(name, opts){ var p = plugin(); if (p && p[name]) { try { var r = p[name](opts || {}); if (r && r.catch) r.catch(function(){}); } catch(e){} } }
  window.__ilBillingState = '';
  window.BillingBridge = {
    getState: function(){ callNative('billingRefresh', {}); return window.__ilBillingState || ''; },
    refresh: function(){ callNative('billingRefresh', {}); },
    buy: function(){ callNative('billingBuy', {}); },
    restore: function(){ callNative('billingRestore', {}); }
  };
  window.AndroidBridge = {
    saveTextFile: function(name, content){ callNative('saveTextFile', {name: name || 'export.txt', content: content || ''}); },
    saveBlob: function(b64, name){ callNative('saveBlob', {base64: b64 || '', name: name || 'export.txt'}); },
    setSubScreen: function(sub){ window.__ilSubScreen = sub; },
    openExternal: function(url){
      var u = (url || '').trim();
      var low = u.toLowerCase();
      if (low.indexOf('http://') !== 0 && low.indexOf('https://') !== 0) return 'badurl';
      callNative('openExternal', {url: u});
      return 'ok';
    }
  };
  window.__ilVoicesJSON = '[]';
  window.TtsBridge = {
    speak: function(text, rate, pitch, voice){ callNative('ttsSpeak', {text: String(text || ''), rate: rate, pitch: pitch, voice: voice || ''}); },
    stop: function(){ callNative('ttsStop', {}); },
    getVoices: function(){ callNative('ttsRefreshVoices', {}); return window.__ilVoicesJSON || '[]'; }
  };
  // Blob-download shim — mirrors the Android shell's BLOB_SHIM exactly:
  // intercept <a download> clicks on blob: URLs and hand the bytes to native.
  function blobToB64(blob, cb){ var r = new FileReader(); r.onload = function(){ cb((r.result || '').split(',')[1] || ''); }; r.readAsDataURL(blob); }
  document.addEventListener('click', function(e){
    var a = e.target && e.target.closest ? e.target.closest('a[download]') : null;
    if (!a) return;
    var href = a.getAttribute('href') || '';
    if (href.indexOf('blob:') === 0) {
      e.preventDefault();
      fetch(href).then(function(r){ return r.blob(); }).then(function(b){
        blobToB64(b, function(b64){ try { window.AndroidBridge.saveBlob(b64, a.getAttribute('download') || 'export.txt'); } catch(x){} });
      }).catch(function(){});
    }
  }, true);
  // Safe-area insets -> the page's __setInsets transport (Android parity).
  function probeInsets(){ try {
    var d = document.createElement('div');
    d.style.cssText = 'position:fixed;top:0;left:0;width:0;visibility:hidden;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)';
    (document.documentElement || document.body).appendChild(d);
    var cs = getComputedStyle(d);
    var t = parseFloat(cs.paddingTop) || 0, b = parseFloat(cs.paddingBottom) || 0;
    d.remove();
    if (window.__setInsets) window.__setInsets(Math.round(t), Math.round(b));
  } catch(e){} }
  document.addEventListener('DOMContentLoaded', function(){ probeInsets(); setTimeout(probeInsets, 600); });
  window.addEventListener('resize', probeInsets);
})();
"""#

    private let store = StoreKitManager()
    private let synthesizer = AVSpeechSynthesizer()
    private var currentUtterance: AVSpeechUtterance?

    override public func load() {
        if let webView = bridge?.webView {
            webView.configuration.userContentController.addUserScript(
                WKUserScript(source: InnerLawBridgePlugin.shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        store.onState = { [weak self] json in self?.pushBilling(json) }
        store.onToast = { [weak self] msg in self?.toast(msg) }
        store.refresh()
        synthesizer.delegate = self
        pushVoices()
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        for delay in [2.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.pushBilling(self.store.stateJSON())
                self.pushVoices()
            }
        }
    }

    @objc private func appDidBecomeActive() {
        store.refresh()
        pushVoices()
        eval("window.__onNativeResume&&window.__onNativeResume()")
    }

    private func eval(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.bridge?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }

    private func pushBilling(_ json: String) {
        eval("window.__ilBillingState=\(jsStringLiteral(json));window.__onBilling&&window.__onBilling(\(jsStringLiteral(json)))")
    }

    private func toast(_ msg: String) {
        eval("window.toast&&window.toast(\(jsStringLiteral(msg)))")
    }

    @objc func billingBuy(_ call: CAPPluginCall) { store.buy(); call.resolve() }
    @objc func billingRestore(_ call: CAPPluginCall) { store.restore(); call.resolve() }
    @objc func billingRefresh(_ call: CAPPluginCall) { store.refresh(); call.resolve() }

    private func presentShare(items: [Any], _ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let vc = self?.bridge?.viewController else { call.resolve(); return }
            let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
            if let pop = activity.popoverPresentationController {
                pop.sourceView = vc.view
                pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 0, height: 0)
            }
            vc.present(activity, animated: true, completion: nil)
            call.resolve()
        }
    }

    @objc func saveTextFile(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? "export.txt"
        let content = call.getString("content") ?? ""
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            presentShare(items: [url], call)
        } catch {
            presentShare(items: [content], call)
        }
    }

    @objc func saveBlob(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? "export.txt"
        let base64 = call.getString("base64") ?? ""
        guard let data = Data(base64Encoded: base64) else {
            presentShare(items: [base64], call)
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            presentShare(items: [url], call)
        } catch {
            call.resolve()
        }
    }

    @objc func openExternal(_ call: CAPPluginCall) {
        let raw = (call.getString("url") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let low = raw.lowercased()
        guard (low.hasPrefix("http://") || low.hasPrefix("https://")), let url = URL(string: raw) else {
            call.resolve()
            return
        }
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        call.resolve()
    }

    // MARK: - TtsBridge (AVSpeechSynthesizer; Android TextToSpeech parity)

    private func voicesJSON() -> String {
        let voices = AVSpeechSynthesisVoice.speechVoices()
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
            .map { ["name": $0.name, "lang": $0.language] }
        guard let data = try? JSONSerialization.data(withJSONObject: voices),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    private func pushVoices() {
        let json = voicesJSON()
        eval("window.__ilVoicesJSON=\(jsStringLiteral(json))")
    }

    @objc func ttsRefreshVoices(_ call: CAPPluginCall) {
        pushVoices()
        call.resolve()
    }

    @objc func ttsSpeak(_ call: CAPPluginCall) {
        let text = call.getString("text") ?? ""
        let rate = call.getDouble("rate") ?? 0.9
        let pitch = call.getDouble("pitch") ?? 1.0
        let voiceName = call.getString("voice") ?? ""
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // QUEUE_FLUSH parity: a new speak replaces the current utterance,
            // and the replaced utterance never reports done.
            self.currentUtterance = nil
            self.synthesizer.stopSpeaking(at: .immediate)
            let utterance = AVSpeechUtterance(string: text)
            utterance.rate = Float(min(max(rate * Double(AVSpeechUtteranceDefaultSpeechRate), 0.0), 1.0))
            utterance.pitchMultiplier = Float(min(max(pitch, 0.5), 2.0))
            if !voiceName.isEmpty {
                let voices = AVSpeechSynthesisVoice.speechVoices()
                if let match = voices.first(where: { $0.name == voiceName || $0.identifier == voiceName })
                    ?? voices.first(where: { $0.name.localizedCaseInsensitiveContains(voiceName) }) {
                    utterance.voice = match
                }
            }
            self.currentUtterance = utterance
            self.synthesizer.speak(utterance)
        }
        call.resolve()
    }

    @objc func ttsStop(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.currentUtterance = nil
            self.synthesizer.stopSpeaking(at: .immediate)
        }
        call.resolve()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard utterance === currentUtterance else { return }
        currentUtterance = nil
        eval("window.__onTtsDone&&window.__onTtsDone()")
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        // A cancel comes from stop/flush, which the page drives itself
        // (it clears its own done handler first) — never report done here.
        if utterance === currentUtterance { currentUtterance = nil }
    }
}
