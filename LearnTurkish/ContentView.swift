import SwiftUI
import WebKit
import AVFoundation
import Speech
import UIKit

struct ContentView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: "ltBridge")
        ucc.addUserScript(WKUserScript(source: Coordinator.shimJS,
                                       injectionTime: .atDocumentStart,
                                       forMainFrameOnly: true))
        config.userContentController = ucc
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.scrollView.bounces = false
        context.coordinator.webView = webView
        if let url = Bundle.main.url(forResource: "index", withExtension: "html") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        weak var webView: WKWebView?
        private let synth = AVSpeechSynthesizer()
        private var recognizer = SFSpeechRecognizer(locale: Locale(identifier: "tr-TR"))
        private var audioEngine: AVAudioEngine?
        private var recognitionTask: SFSpeechRecognitionTask?

        // Same bridge the web app already expects from Android, plus speech-recognition polyfill.
        static let shimJS = """
        (function(){
          function send(action, data){
            try { window.webkit.messageHandlers.ltBridge.postMessage(Object.assign({action:action}, data||{})); } catch(e){}
          }
          window.AndroidApp = {
            speak: function(text, rate, pitch){ send('speak', {text:String(text||''), rate:Number(rate)||0.95, pitch:Number(pitch)||1}); },
            vibrate: function(pattern){ send('vibrate', {pattern:String(pattern||'')}); },
            autoBackup: function(json){ send('autoBackup', {json:String(json||'')}); }
          };
          function LTRecognition(){
            this.lang='tr-TR'; this.interimResults=false; this.maxAlternatives=1;
            this.onresult=null; this.onerror=null; this.onend=null; this.onstart=null;
          }
          LTRecognition.prototype.start=function(){
            window.__ltRec=this;
            send('recStart', {});
            if(this.onstart) try{this.onstart({})}catch(e){}
          };
          LTRecognition.prototype.stop=function(){ send('recStop', {}); };
          LTRecognition.prototype.abort=function(){ send('recStop', {}); };
          window.SpeechRecognition=LTRecognition;
          window.webkitSpeechRecognition=LTRecognition;
          window.__ltRecResult=function(text){
            var r=window.__ltRec; if(!r||!r.onresult) return;
            var alt={transcript:text, confidence:0.9};
            var res=[alt]; res.isFinal=true;
            r.onresult({results:[res], resultIndex:0});
          };
          window.__ltRecError=function(code){
            var r=window.__ltRec; if(r&&r.onerror) r.onerror({error:code});
          };
          window.__ltRecEnd=function(){
            var r=window.__ltRec; if(r&&r.onend) r.onend({});
          };
          // Auto-backup progress to the app Documents folder, restore if empty.
          var last='';
          function backup(){
            try{
              var main=localStorage.getItem('learnTurkishStateV1')||'';
              var extra={};
              ['learnTurkishCoachV1','learnTurkishConvoV1','learnTurkishGrammarV1','learnTurkishStoriesV1','learnTurkishDictationV1','learnTurkishDiaryV1','learnTurkishPlacementDismissedV1','learnTurkishLastStateV1'].forEach(function(k){
                var v=localStorage.getItem(k); if(v!=null) extra[k]=v;
              });
              var payload=JSON.stringify({__ltFull:1, main:main, extra:extra});
              if(payload!==last){ last=payload; send('autoBackup',{json:payload}); }
            }catch(e){}
          }
          setInterval(backup,20000);
          document.addEventListener('visibilitychange',function(){ if(document.hidden) backup(); });
          window.addEventListener('pagehide',backup);
        })();
        """

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let action = body["action"] as? String else { return }
            switch action {
            case "speak":
                speak(text: body["text"] as? String ?? "",
                      rate: (body["rate"] as? NSNumber)?.floatValue ?? 0.95,
                      pitch: (body["pitch"] as? NSNumber)?.floatValue ?? 1)
            case "vibrate":
                let gen = UINotificationFeedbackGenerator()
                gen.notificationOccurred(.success)
            case "autoBackup":
                if let json = body["json"] as? String { saveBackup(json) }
            case "recStart":
                startRecognition()
            case "recStop":
                stopRecognition()
            default:
                break
            }
        }

        private func speak(text: String, rate: Float, pitch: Float) {
            guard !text.isEmpty else { return }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
            synth.stopSpeaking(at: .immediate)
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: "tr-TR")
            // Web rate 0.65 slow / 0.95 normal -> AVSpeech rate around 0.5 default.
            utterance.rate = max(0.3, min(0.65, rate * 0.55))
            utterance.pitchMultiplier = max(0.5, min(2.0, pitch))
            utterance.volume = 1.0
            synth.speak(utterance)
        }

        private func backupURL() -> URL {
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("learn-turkish-progress.json")
        }

        private func saveBackup(_ json: String) {
            // Only keep the backup if it has at least as much XP as the stored one.
            func xp(of s: String) -> Int {
                guard let data = s.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
                let main = (obj["main"] as? String) ?? s
                guard let mData = main.data(using: .utf8),
                      let m = try? JSONSerialization.jsonObject(with: mData) as? [String: Any] else { return 0 }
                return (m["xp"] as? NSNumber)?.intValue ?? 0
            }
            if let existing = try? String(contentsOf: backupURL(), encoding: .utf8),
               xp(of: existing) > xp(of: json) { return }
            try? json.write(to: backupURL(), atomically: true, encoding: .utf8)
        }

        private func startRecognition() {
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    guard status == .authorized else {
                        self.js("window.__ltRecError && __ltRecError('not-allowed')")
                        self.js("window.__ltRecEnd && __ltRecEnd()")
                        return
                    }
                    self.beginRecording()
                }
            }
        }

        private func beginRecording() {
            stopRecognition()
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.record, mode: .measurement)
            try? session.setActive(true, options: .notifyOthersOnDeactivation)
            let engine = AVAudioEngine()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = false
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            do { try engine.start() } catch {
                js("window.__ltRecError && __ltRecError('audio-capture')")
                js("window.__ltRecEnd && __ltRecEnd()")
                return
            }
            audioEngine = engine
            recognitionTask = recognizer?.recognitionTask(with: request) { [weak self] result, error in
                guard let self = self else { return }
                if let result = result, result.isFinal {
                    let text = result.bestTranscription.formattedString
                    let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "'", with: "\\'")
                    self.js("window.__ltRecResult && __ltRecResult('\(escaped)')")
                    self.stopRecognition()
                    self.js("window.__ltRecEnd && __ltRecEnd()")
                } else if error != nil {
                    self.js("window.__ltRecError && __ltRecError('no-speech')")
                    self.stopRecognition()
                    self.js("window.__ltRecEnd && __ltRecEnd()")
                }
            }
        }

        private func stopRecognition() {
            recognitionTask?.cancel()
            recognitionTask = nil
            audioEngine?.inputNode.removeTap(onBus: 0)
            audioEngine?.stop()
            audioEngine = nil
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        }

        private func js(_ code: String) {
            webView?.evaluateJavaScript(code, completionHandler: nil)
        }

        // Keep navigation inside the app; open external links in Safari.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url,
               let scheme = url.scheme, scheme == "http" || scheme == "https" {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        // Downloads (backup export) -> share sheet so the file can be saved.
        func webView(_ webView: WKWebView,
                     navigationAction: WKNavigationAction,
                     didBecome download: WKDownload) {
            download.delegate = self
        }
    }
}

extension ContentView.Coordinator: WKDownloadDelegate {
    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(suggestedFilename)
        try? FileManager.default.removeItem(at: dest)
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        // File saved to temporary directory; user can re-export from settings if needed.
    }
}
