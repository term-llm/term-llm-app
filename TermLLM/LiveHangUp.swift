import Foundation

extension Notification.Name {
    /// Posted on the main thread just before this app starts music or a podcast.
    static let appWillStartPlayback = Notification.Name("termllm.appWillStartPlayback")
}

/// Ends the page's live voice call when this app starts audio: an open call
/// keeps listening, so it hears the music and talks over it. Like
/// `VoiceLaunchScript`, it only presses the page's own Stop button and never
/// reaches into frontend stores.
///
/// When the agent started the audio through a device tool, the call must stay
/// up until that tool's result reaches the server, or the voice turn records
/// the tool as failed. The installed script watches (via resource timing, so
/// the page's fetch is untouched) for a live tool result upload to finish.
enum LiveHangUp {
    /// How long a deferred hang-up waits for the tool result upload.
    static let toolResultGrace: Duration = .seconds(4)

    /// Installed at document start in the main frame.
    static let userScript = """
    (() => {
      'use strict';
      if (window.__termLLMLiveHangUp) return;
      const RESULT = /\\/v1\\/live\\/sessions\\/[^/]+\\/tool_calls\\/[^/]+\\/result$/;
      let pending = false;
      const stopButton = () => {
        const buttons = [...document.querySelectorAll('button')].filter((b) => !b.disabled);
        return buttons.find((b) => b.closest('section[aria-label="Live voice"]') && b.textContent.trim() === 'Stop') ||
          buttons.find((b) => b.getAttribute('aria-label') === 'Stop live voice');
      };
      const stop = () => {
        pending = false;
        const button = stopButton();
        if (!button) return 'idle';
        button.click();
        return 'stopped';
      };
      try {
        new PerformanceObserver((list) => {
          if (!pending) return;
          for (const entry of list.getEntries()) {
            let path = '';
            try { path = new URL(entry.name).pathname; } catch { continue; }
            if (RESULT.test(path)) { stop(); return; }
          }
        }).observe({ type: 'resource' });
      } catch {}
      Object.defineProperty(window, '__termLLMLiveHangUp', {
        value: Object.freeze({
          hasCall() { return !!stopButton(); },
          // afterToolResult: wait for the next live tool result upload to finish.
          request(afterToolResult) {
            if (!stopButton()) { pending = false; return 'idle'; }
            if (!afterToolResult) return stop();
            pending = true;
            return 'pending';
          },
          // Retiring a document/bridge must not stop a later voice call.
          cancel() { pending = false; return 'idle'; },
          // The grace period ran out: end a still-pending call regardless.
          flush() { return pending ? stop() : 'idle'; },
        }),
        configurable: true,
      });
    })();
    """

    static func requestScript(afterToolResult: Bool) -> String {
        "window.__termLLMLiveHangUp?.request(\(afterToolResult)); void 0;"
    }

    static let flushScript = "window.__termLLMLiveHangUp?.flush(); void 0;"
    static let cancelScript = "window.__termLLMLiveHangUp?.cancel(); void 0;"
}

#if os(iOS)
import WebKit

/// One outstanding WebKit promise per stretch of playback. Only a Boolean
/// crosses to native, never microphone samples. A late reply from a paused
/// or replaced episode cannot interrupt the next one.
@MainActor
final class LivePodcastMic {
    private weak var view: WKWebView?
    private var request: String?

    init(_ view: WKWebView) { self.view = view }

    func watch(_ onResult: @escaping @MainActor (Bool) -> Void) {
        guard request == nil else { return }
        guard let view else { onResult(false); return }
        let id = UUID().uuidString
        request = id
        view.callAsyncJavaScript("return await window.__termLLMPodcastMic?.watch(id)", arguments: ["id": id],
                                 in: nil, in: .page) { [weak self] result in
            guard let self, self.request == id else { return }
            self.request = nil
            onResult((try? result.get() as? Bool) == true)
        }
    }

    func cancel() {
        guard let id = request else { return }
        request = nil
        view?.evaluateJavaScript("window.__termLLMPodcastMic?.cancel('\(id)'); void 0", completionHandler: nil)
    }

    static let processor = """
    // Run on the audio clock. A retained/offscreen WKWebView can throttle DOM
    // timers to ~1 Hz. Only a speech edge leaves the worklet, never samples.
    class PodcastSpeech extends AudioWorkletProcessor {
      constructor() {
        super();
        this.step = Math.max(1, Math.round(sampleRate / 8000));
        this.rate = sampleRate / this.step;
        this.frame = new Float32Array(Math.round(this.rate * 0.03));
        this.offset = this.sum = this.n = this.hits = this.periodic = 0;
        this.floor = 0.003;
      }
      // Simple voiced-sound check. Normalized correlation over plausible pitch
      // periods rejects sustained broadband noise that defeats an RMS-only gate.
      voiced() {
        const f = this.frame;
        for (let lag = Math.ceil(this.rate / 380); lag <= this.rate / 80; lag++) {
          let xy = 0, xx = 0, yy = 0;
          for (let i = lag; i < f.length; i++) {
            const x = f[i], y = f[i-lag];
            xy += x*y; xx += x*x; yy += y*y;
          }
          if (xy > 0.55 * Math.sqrt(xx * yy)) return true;
        }
        return false;
      }
      speech() {
        let energy = 0;
        for (let i = 0; i < this.frame.length; i++) energy += this.frame[i] ** 2;
        const rms = Math.sqrt(energy / this.frame.length);
        if (rms <= Math.max(0.008, 2.5 * this.floor)) {
          this.floor += (rms - this.floor) * 0.08;
          this.hits = this.periodic = 0;
          return false;
        }
        this.hits++;
        if (this.voiced()) this.periodic++;
        return this.hits >= 3 && this.periodic >= 2;
      }
      process(inputs) {
        const samples = inputs[0]?.[0];
        if (!samples) return true;
        for (let i = 0; i < samples.length; i++) {
          this.sum += samples[i];
          if (++this.n < this.step) continue;
          this.frame[this.offset++] = this.sum / this.step;
          this.sum = this.n = 0;
          if (this.offset < this.frame.length) continue;
          this.offset = 0;
          if (this.speech()) { this.port.postMessage(true); return false; }
        }
        return true;
      }
    }
    registerProcessor('podcast-speech', PodcastSpeech);
    """

    static func script(origin: String) -> String {
        let module = String(decoding: JSONValue.string(processor).encoded(), as: UTF8.self)
        let literal = String(decoding: JSONValue.string(origin).encoded(), as: UTF8.self)
        return """
        (() => {
          'use strict';
          if (location.origin !== \(literal) || window.__termLLMPodcastMic) return;
          // Patch the prototype: WebKit may discard the `navigator.mediaDevices`
          // wrapper, and any property set on it, at the next garbage collection.
          const devices = window.MediaDevices?.prototype;
          const original = devices?.getUserMedia;
          if (typeof original !== 'function' || typeof WeakRef !== 'function') return;
          // Remember only the page's own input. Never open a mic, clone/stop tracks,
          // observe remote playback, or keep the capture alive after Live releases it.
          const inputs = new Set();
          const active = () => {
            const streams = [];
            for (const ref of inputs) {
              const stream = ref.deref();
              if (stream?.getAudioTracks().some(t => t.readyState === 'live')) streams.push(stream);
              else inputs.delete(ref);
            }
            return streams.length === 1 ? streams[0] : null;
          };
          let pending = null;
          try {
            devices.getUserMedia = function (...args) {
              const request = original.apply(this, args);
              request.then(stream => {
                if (!stream.getAudioTracks().length) return;
                inputs.add(new WeakRef(stream));
                if (active() !== pending?.stream) pending?.finish(false);
              }, () => {});
              return request;
            };
          } catch { return; }
          const available = () => {
            const tracks = active()?.getAudioTracks();
            return !!(tracks?.length === 1 && tracks[0].enabled && !tracks[0].muted &&
                      window.__termLLMLiveHangUp?.hasCall());
          };
          const cancel = id => { if (pending?.id === id) pending.finish(false); };
          const watch = id => new Promise(resolve => {
            pending?.finish(false);
            if (!available()) { resolve(false); return; }
            const stream = active();
            const track = stream.getAudioTracks()[0];
            let ctx, source, meter, timer;
            const finish = speech => {
              if (pending?.id !== id) return;
              pending = null;
              clearInterval(timer);
              if (meter) { meter.port.onmessage = null; meter.disconnect(); }
              track.removeEventListener('ended', ended);
              track.removeEventListener('mute', ended);
              try { source?.disconnect(); } catch {}
              try { ctx?.close().catch(() => {}); } catch {}
              resolve(speech);
            };
            const ended = () => finish(false);
            pending = { id, stream, finish };
            track.addEventListener('ended', ended);
            track.addEventListener('mute', ended);
            const start = async () => {
              ctx = new AudioContext();
              let clock = -1;
              // A stalled or suspended monitor is not permission to play over Live.
              timer = setInterval(() => {
                if (ctx.currentTime === clock || !track.enabled || track.readyState !== 'live') ended();
                clock = ctx.currentTime;
              }, 1500);
              const url = URL.createObjectURL(new Blob([\(module)], {type: 'text/javascript'}));
              try { await Promise.all([ctx.resume(), ctx.audioWorklet.addModule(url)]); }
              finally { URL.revokeObjectURL(url); }
              if (pending?.id !== id) return;
              source = ctx.createMediaStreamSource(stream);
              const filter = ctx.createBiquadFilter();
              filter.type = 'highpass'; filter.frequency.value = 120;
              meter = new AudioWorkletNode(ctx, 'podcast-speech');
              meter.port.onmessage = event => finish(event.data === true);
              meter.onprocessorerror = ended;
              // Never connect to ctx.destination, even silently: iOS interrupts
              // a context with an output when the app leaves the foreground. The
              // worklet runs without one, and keeps listening in the background.
              source.connect(filter); filter.connect(meter);
            };
            start().catch(ended);
          });
          addEventListener('pagehide', () => pending?.finish(false));
          Object.defineProperty(window, '__termLLMPodcastMic', { value: Object.freeze({ available, watch, cancel }) });
        })();
        """
    }
}
#endif
