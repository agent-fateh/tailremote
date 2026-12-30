// Phone microphone -> remote host virtual microphone.
//
// Audio is 24 kHz mono signed 16-bit little-endian PCM in 20 ms pieces (480 samples).
// Each piece travels as one 964-byte message on a dedicated "mic" data channel:
//   [0x20, version 0, sequence uint16 LE, 960 bytes of PCM]
// Mic on/off goes on the reliable input channel as [0x21, 1|0]; the host answers [0x17, state].

export const MIC_AUDIO = 0x20;
export const MIC_CONTROL = 0x21;
export const MIC_ARM = 0x22;
export const MIC_STATE_OFF = 0;
export const MIC_STATE_ON = 1;
export const MIC_STATE_NO_DEVICE = 2;
export const MIC_STATE_FAILED = 3;
export const MIC_STATE_IN_USE = 4;

const SAMPLE_RATE = 24000;
const FRAME_SAMPLES = 480;
const MESSAGE_BYTES = 4 + FRAME_SAMPLES * 2;
// About 100 ms of audio (5 pieces); beyond this the piece is skipped instead of queued.
const MAX_BUFFERED_BYTES = MESSAGE_BYTES * 5;
const HIDDEN_GRACE_MS = 60000;

const WORKLET_SOURCE = `
class MicPcm extends AudioWorkletProcessor {
  constructor() {
    super();
    this.step = sampleRate / ${SAMPLE_RATE};
    this.pos = 0;
    this.prev = 0;
    this.buf = new Int16Array(${FRAME_SAMPLES});
    this.n = 0;
  }
  process(inputs) {
    const ch = inputs[0] && inputs[0][0];
    if (!ch || !ch.length) return true;
    const len = ch.length;
    let pos = this.pos;
    while (Math.floor(pos) + 1 < len) {
      const i = Math.floor(pos);
      const f = pos - i;
      const a = i < 0 ? this.prev : ch[i];
      const v = Math.max(-1, Math.min(1, a + (ch[i + 1] - a) * f));
      this.buf[this.n++] = v < 0 ? v * 32768 : v * 32767;
      if (this.n === ${FRAME_SAMPLES}) {
        this.port.postMessage(this.buf.buffer, [this.buf.buffer]);
        this.buf = new Int16Array(${FRAME_SAMPLES});
        this.n = 0;
      }
      pos += this.step;
    }
    this.pos = pos - len;
    this.prev = ch[len - 1];
    return true;
  }
}
registerProcessor('tailremote-mic-pcm', MicPcm);
`;

// Reason codes (third byte of the control message, for the host's log only).
export const MIC_REASON_USER = 0;
export const MIC_REASON_HIDDEN = 1;
export const MIC_REASON_PAGEHIDE = 2;
export const MIC_REASON_TRACK_ENDED = 3;
export const MIC_REASON_AUDIO_INTERRUPTED = 4;
export const MIC_REASON_SESSION_ENDED = 5;
export const MIC_REASON_AUTO_RELEASED = 6;

export function micControlMessage(on, reason = MIC_REASON_USER) {
  return Uint8Array.of(MIC_CONTROL, on ? 1 : 0, reason & 0xff);
}

export function micArmMessage(on) {
  return Uint8Array.of(MIC_ARM, on ? 1 : 0);
}

export function micAudioMessage(seq, pcm) {
  const out = new Uint8Array(MESSAGE_BYTES);
  out[0] = MIC_AUDIO;
  out[1] = 0;
  out[2] = seq & 0xff;
  out[3] = (seq >> 8) & 0xff;
  out.set(new Uint8Array(pcm.buffer || pcm, pcm.byteOffset || 0, FRAME_SAMPLES * 2), 4);
  return out;
}

export function micErrorKey(error) {
  const name = error?.name;
  if (name === 'NotAllowedError' || name === 'SecurityError') return 'mic.denied';
  if (name === 'NotFoundError' || name === 'OverconstrainedError') return 'mic.noDevice';
  return 'mic.failed';
}

export function micStateErrorKey(state) {
  if (state === MIC_STATE_NO_DEVICE) return 'mic.noDriver';
  if (state === MIC_STATE_IN_USE) return 'mic.inUse';
  if (state === MIC_STATE_FAILED) return 'mic.failed';
  return null;
}

export function installMic({ button, getCurrent, t, showToast, afterStart }) {
  // One button, three looks:
  //   off        aria-pressed="false"  nothing happens
  //   listening  aria-pressed="mixed"  the host watches for apps that record; nothing is captured yet
  //   live       aria-pressed="true"   the phone microphone is streaming to the host
  // The first tap puts the button in "listening". When another app on the host starts recording from
  // the virtual mic, the page starts the microphone by itself and stops it when that app stops.
  let capture = null; // { session, stream, context, node, source, url, auto, live }
  let starting = false;
  let listening = false;
  let pendingArm = false;
  let needsTap = false; // an automatic start was refused by the browser; the next tap starts it
  // The audio context is created inside the tap that arms the button, because iOS only allows audio
  // to start from a user gesture.
  let shared = null; // { context, url, ready }

  const render = () => {
    const live = !!capture?.live;
    const waiting = listening || pendingArm;
    button.setAttribute('aria-pressed', live ? 'true' : waiting ? 'mixed' : 'false');
    button.title = live ? t('toolbar.micOff') : waiting ? t('toolbar.micListening') : t('toolbar.micOn');
  };

  function closeShared() {
    if (!shared) return;
    const { context, url } = shared;
    shared = null;
    context?.close?.().catch(() => {});
    if (url) URL.revokeObjectURL(url);
  }

  function stop({ notifyHost = true, reason = MIC_REASON_USER } = {}) {
    const active = capture;
    capture = null;
    starting = false;
    if (!active) { render(); return; }
    const { session, stream, context, node, source, url } = active;
    if (session) {
      session.onMicState = null;
      session.stopMic = null;
      if (notifyHost) {
        try { session.sendMicControl?.(false, reason); } catch { /* channel already closed */ }
      }
    }
    try { node?.port && (node.port.onmessage = null); } catch { /* ignore */ }
    try { source?.disconnect(); } catch { /* ignore */ }
    try { node?.disconnect(); } catch { /* ignore */ }
    for (const track of stream?.getTracks?.() || []) track.stop();
    if (context && context !== shared?.context) context.close?.().catch(() => {});
    if (url) URL.revokeObjectURL(url);
    render();
  }

  async function start({ auto = false } = {}) {
    const session = getCurrent();
    if (!session?.id || starting || capture) return;
    starting = true;
    let stream = null;
    let context = null;
    let url = null;
    try {
      // For a manual start, getUserMedia runs inside the tap so iOS Safari can show its prompt.
      stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1 },
        video: false,
      });
      if (getCurrent() !== session || !session.id) throw Object.assign(new Error('session ended'), { silent: true });
      if (shared && shared.context.state !== 'closed') {
        await shared.ready;
        context = shared.context;
      } else {
        const AudioCtx = window.AudioContext || window.webkitAudioContext;
        context = new AudioCtx({ latencyHint: 'interactive' });
        url = URL.createObjectURL(new Blob([WORKLET_SOURCE], { type: 'text/javascript' }));
        await context.audioWorklet.addModule(url);
      }
      const source = context.createMediaStreamSource(stream);
      const node = new AudioWorkletNode(context, 'tailremote-mic-pcm', { numberOfInputs: 1, numberOfOutputs: 0, channelCount: 1 });
      source.connect(node);
      if (context.state === 'suspended') await context.resume();
      const channel = session.openMicChannel();
      let seq = 0;
      let hostOn = false;
      node.port.onmessage = ({ data }) => {
        if (!hostOn || channel.readyState !== 'open') return;
        if (channel.bufferedAmount > MAX_BUFFERED_BYTES) return;
        channel.send(micAudioMessage(seq, new Int16Array(data)));
        seq = (seq + 1) & 0xffff;
      };
      capture = { session, stream, context, node, source, url, auto, live: false };
      session.stopMic = () => stop({ notifyHost: false, reason: MIC_REASON_SESSION_ENDED });
      // iOS can end the capture or interrupt audio (another audio source, a call, a route change).
      // Try to continue after an interruption; if the track is gone, say so instead of staying "on".
      for (const track of stream.getAudioTracks()) {
        track.onended = () => {
          if (capture?.session !== session) return;
          stop({ reason: MIC_REASON_TRACK_ENDED });
          showToast(t('mic.stopped'), 5000);
        };
      }
      context.onstatechange = async () => {
        if (capture?.session !== session || context.state === 'running') return;
        try {
          await context.resume();
        } catch { /* handled below */ }
        if (capture?.session === session && context.state !== 'running') {
          stop({ reason: MIC_REASON_AUDIO_INTERRUPTED });
          showToast(t('mic.stopped'), 5000);
        }
      };
      session.onMicState = (state) => {
        if (capture?.session !== session) return;
        if (state === MIC_STATE_ON) {
          hostOn = true;
          capture.live = true;
          render();
          afterStart?.();
          return;
        }
        const key = micStateErrorKey(state);
        stop({ notifyHost: false });
        if (key) showToast(t(key), 5000);
      };
      needsTap = false;
      session.sendMicControl(true);
    } catch (error) {
      if (capture?.session === session) stop();
      else {
        for (const track of stream?.getTracks?.() || []) track.stop();
        if (context && context !== shared?.context) context.close?.().catch(() => {});
        if (url) URL.revokeObjectURL(url);
      }
      if (!error?.silent) {
        // An automatic start has no tap behind it, so the browser may refuse it: ask for a tap.
        const refused = error?.name === 'NotAllowedError' || error?.name === 'SecurityError';
        if (auto && refused) needsTap = true;
        showToast(t(auto && refused ? 'mic.tapToAllow' : micErrorKey(error)), 5000);
      }
    } finally {
      starting = false;
      render();
    }
  }

  function resetListening(session) {
    listening = false;
    pendingArm = false;
    needsTap = false;
    closeShared();
    if (session) {
      session.onMicRequest = null;
      session.onMicArmState = null;
      session.micAutoEnd = null;
    }
    render();
  }

  function turnOff(session) {
    try { session?.sendMicArm?.(false); } catch { /* channel already closed */ }
    if (capture) stop({ reason: MIC_REASON_USER });
    resetListening(session);
  }

  function arm(session) {
    pendingArm = true;
    // Created inside the tap on purpose (see the note above).
    try {
      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      const context = new AudioCtx({ latencyHint: 'interactive' });
      const url = URL.createObjectURL(new Blob([WORKLET_SOURCE], { type: 'text/javascript' }));
      const ready = context.audioWorklet.addModule(url).then(() => context.resume()).catch(() => {});
      shared = { context, url, ready };
    } catch { shared = null; }
    session.onMicArmState = (state) => {
      if (getCurrent() !== session) return;
      if (state === 1) {
        pendingArm = false;
        listening = true;
        render();
        return;
      }
      resetListening(session);
      if (state === MIC_STATE_NO_DEVICE) showToast(t('mic.noDriver'), 5000);
    };
    session.onMicRequest = (requested) => {
      if (getCurrent() !== session || !listening) return;
      if (requested) {
        if (!capture && !starting) start({ auto: true });
      } else if (capture?.auto) {
        stop({ reason: MIC_REASON_AUTO_RELEASED });
      }
    };
    session.micAutoEnd = () => resetListening(session);
    if (!session.sendMicArm?.(true)) resetListening(session);
    else render();
  }

  button.onclick = () => {
    const session = getCurrent();
    if (!session?.id) return;
    if (needsTap) {
      // The browser refused the automatic start; this tap is the permission gesture.
      start();
      return;
    }
    if (capture || listening || pendingArm) turnOff(session);
    else arm(session);
  };

  // The mic never stays on when the page is hidden (phone locked, tab switched).
  // A short interruption (notification, Control Center, quick app switch) is tolerated: the mic
  // stops only if the page stays hidden for HIDDEN_GRACE_MS.
  let hiddenTimer = 0;
  document.addEventListener('visibilitychange', () => {
    clearTimeout(hiddenTimer);
    hiddenTimer = 0;
    if (document.visibilityState === 'hidden') {
      if (capture) hiddenTimer = setTimeout(() => stop({ reason: MIC_REASON_HIDDEN }), HIDDEN_GRACE_MS);
    } else {
      shared?.context?.resume?.().catch(() => {});
    }
  });
  window.addEventListener('pagehide', () => stop({ reason: MIC_REASON_PAGEHIDE }));
  render();

  return {
    stop,
    setAvailable: (available) => {
      button.hidden = !available;
      if (!available) turnOff(getCurrent());
    },
  };
}
