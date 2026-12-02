import { createTracker, EXERCISES, measurePose, summarize } from './engine.mjs';

const $ = id => document.getElementById(id);
const video = $('source-video');
const canvas = $('canvas');
const ctx = canvas.getContext('2d', { alpha: false });
const replay = $('replay-video');
const embedded = window.parent !== window;
const labels = { counted: 'Counted', short: 'Short range', unverified: 'Unverified' };
const phases = { waiting: 'Waiting for start position', ready: 'Ready', descending: 'Lowering', bottom: 'Bottom target reached', ascending: 'Rising', reposition: 'Reposition to track' };
const poseLines = [[11, 12], [11, 13], [13, 15], [12, 14], [14, 16], [11, 23], [12, 24], [23, 24], [23, 25], [25, 27], [27, 31], [24, 26], [26, 28], [28, 32]];
const state = {
  scope: embedded ? null : 'standalone', source: null, generation: 0, stream: null, objectUrl: null,
  request: 0, lastFrame: -1, lastSampleAt: -Infinity, runner: null, load: null, facing: 'user', mirror: true,
  sample: null, streak: 0, session: null, finishing: false, report: null, replayUrl: null,
  replayName: '', reviewingReplay: null, record: null, audio: null, loading: false,
  workoutExercise: null, workoutReportId: null, applying: false
};
const timeLabel = seconds => `${Math.floor(seconds / 60)}:${String(Math.floor(seconds % 60)).padStart(2, '0')}`;
const degrees = value => Number.isFinite(value) ? `${Math.round(value)}°` : '–';
const duration = value => Number.isFinite(value) ? `${value.toFixed(2)} s` : '–';
const definition = () => EXERCISES[$('exercise').value];
const cap = string => string.charAt(0).toUpperCase() + string.slice(1);

function status(message, error = false) {
  $('status').textContent = message;
  $('status').dataset.error = String(error);
}

function targets() {
  const top = $('top').valueAsNumber;
  const bottom = $('bottom').valueAsNumber;
  if (!$('top').validity.valid || !$('bottom').validity.valid || top - bottom < 22) {
    status('Set a top angle at least 22° higher than the bottom angle.', true);
    return null;
  }
  return { top, bottom };
}

function controls() {
  const camera = state.source === 'camera';
  const clip = state.source === 'clip';
  const running = Boolean(state.session);
  const locked = state.loading || state.finishing || running;
  $('intro').hidden = camera || clip;
  video.hidden = canvas.hidden = !(camera || clip);
  $('enable').disabled = !state.scope || locked;
  $('upload').disabled = !state.scope || locked;
  $('demo').disabled = !state.scope || locked;
  $('demo').hidden = Boolean(state.workoutExercise);
  $('start').hidden = !camera || locked;
  $('start').disabled = state.streak < 3;
  $('analyze').hidden = !clip || locked;
  $('end').hidden = !running || state.finishing;
  $('end').textContent = clip ? 'Stop & review scanned portion' : 'End set & review';
  $('close-source').hidden = !camera && !clip;
  $('close-source').disabled = locked;
  $('flip').hidden = !camera || locked;
  $('mirror').hidden = !camera || locked;
  $('record-option').hidden = !camera || locked || !globalThis.MediaRecorder || !canvas.captureStream;
  $('settings').disabled = locked;
  $('exercise').disabled = Boolean(state.workoutExercise);
  $('calibrate').disabled = !camera || state.streak < 3;
  $('feed').hidden = !camera && !clip;
  $('feed').textContent = clip ? 'Local clip' : state.record ? 'Recording replay' : 'Camera on';
  $('elapsed').hidden = !running;
}

function signal(phase, sample, streak = 0) {
  $('phase').textContent = phases[phase] || phase;
  $('angle').textContent = degrees(sample?.angle);
  const side = sample ? ` · ${cap(sample.side)}` : '';
  $('signal').textContent = sample ? `${streak >= 3 ? 'Pose visible' : 'Checking pose'}${side}` : 'Pose out of view';
  $('signal').dataset.lost = String(!sample);
}

function updateCount(reps) {
  const results = summarize(reps);
  for (const key of Object.keys(labels)) $(key).textContent = results[key];
}

function resetCounter() {
  state.sample = null;
  state.streak = 0;
  state.lastSampleAt = -Infinity;
  updateCount([]);
  $('angle').textContent = '–';
  $('phase').textContent = state.source ? 'Checking framing' : 'Waiting for a source';
  $('signal').textContent = 'No pose yet';
  $('signal').dataset.lost = 'false';
}

function setExercise() {
  const exercise = definition();
  $('top').value = exercise.top;
  $('bottom').value = exercise.bottom;
  $('angle-label').textContent = exercise.angleLabel;
  $('setup-guide').textContent = exercise.setup;
  state.sample = null;
  state.streak = 0;
  controls();
}

async function getRunner() {
  if (!state.load) {
    state.load = import('./pose.mjs').then(({ loadPose }) => loadPose()).then(runner => {
      state.runner = runner;
      return runner;
    }).catch(error => {
      state.load = null;
      throw error;
    });
  }
  return state.load;
}

function cancelFrame() {
  if (video.cancelVideoFrameCallback) video.cancelVideoFrameCallback(state.request);
  else cancelAnimationFrame(state.request);
  state.request = 0;
}

function queueFrame() {
  state.request = video.requestVideoFrameCallback ? video.requestVideoFrameCallback(loop) : requestAnimationFrame(loop);
}

function closeInput() {
  state.generation++;
  cancelFrame();
  state.lastFrame = -1;
  state.stream?.getTracks().forEach(track => track.stop());
  state.stream = null;
  video.pause();
  video.srcObject = null;
  video.removeAttribute('src');
  video.load();
  if (state.objectUrl) URL.revokeObjectURL(state.objectUrl);
  state.objectUrl = null;
  state.source = null;
  state.sample = null;
  state.streak = 0;
  state.loading = false;
  controls();
}

function draw(landmarks) {
  const { videoWidth: width, videoHeight: height } = video;
  const scale = Math.min(1, 960 / Math.max(width, height));
  const w = Math.round(width * scale);
  const h = Math.round(height * scale);
  if (canvas.width !== w || canvas.height !== h) {
    canvas.width = w;
    canvas.height = h;
  }
  const mirror = state.source === 'camera' && state.mirror;
  ctx.setTransform(mirror ? -1 : 1, 0, 0, 1, mirror ? w : 0, 0);
  ctx.drawImage(video, 0, 0, w, h);
  if (!landmarks) return;
  ctx.strokeStyle = '#d5ff3f';
  ctx.lineWidth = Math.max(2, w / 320);
  ctx.beginPath();
  for (const [a, b] of poseLines) {
    const from = landmarks[a];
    const to = landmarks[b];
    if (from?.visibility < .58 || to?.visibility < .58 || !from || !to) continue;
    ctx.moveTo(from.x * w, from.y * h);
    ctx.lineTo(to.x * w, to.y * h);
  }
  ctx.stroke();
}

function cue(outcome) {
  if (!$('audio').checked || state.source !== 'camera') return;
  try {
    const audio = state.audio;
    if (audio?.state === 'running') {
      const oscillator = audio.createOscillator();
      const gain = audio.createGain();
      oscillator.type = 'sine';
      oscillator.frequency.value = { counted: 690, bottom: 510, short: 350 }[outcome] ?? 260;
      gain.gain.setValueAtTime(.08, audio.currentTime);
      gain.gain.exponentialRampToValueAtTime(.001, audio.currentTime + .16);
      oscillator.connect(gain).connect(audio.destination);
      oscillator.start();
      oscillator.stop(audio.currentTime + .17);
    }
    if (outcome === 'short' && 'speechSynthesis' in window && !speechSynthesis.speaking) {
      speechSynthesis.speak(new SpeechSynthesisUtterance('Short of your selected range.'));
    }
  } catch { /* Audio is optional. */ }
}

function addRep(session, rep) {
  if (!rep) return;
  session.reps.push(rep);
  updateCount(session.reps);
  cue(rep.outcome);
}

function processFrame(now, metadata) {
  const sampleTime = metadata?.mediaTime ?? video.currentTime;
  const counts = video.getVideoPlaybackQuality?.();
  const presented = metadata?.presentedFrames ?? (counts?.totalVideoFrames > 0 ? counts.totalVideoFrames - counts.droppedVideoFrames : sampleTime);
  if (presented === state.lastFrame || !video.videoWidth || video.readyState < 2) return;
  state.lastFrame = presented;
  const landmarks = state.runner.detect(video, now);
  draw(landmarks);
  const session = state.session;
  const chosen = session?.lockedSide ?? $('side').value;
  const measured = landmarks && measurePose(landmarks, $('exercise').value, video.videoWidth, video.videoHeight, chosen);
  const sameSide = measured && (!state.sample || measured.side === state.sample.side);
  state.streak = measured ? (sameSide ? state.streak + 1 : 1) : 0;
  state.sample = measured || null;
  state.lastSampleAt = measured ? now : -Infinity;
  if (!session) {
    signal(state.streak >= 3 ? 'Ready to start' : 'Checking framing', measured, state.streak);
    $('start').disabled = state.streak < 3;
    $('calibrate').disabled = state.streak < 3;
    return;
  }
  if (session.lockedSide === 'auto' && state.streak >= 3) session.lockedSide = measured.side;
  const elapsed = state.source === 'clip' ? sampleTime : Math.max(0, (now - session.created) / 1000);
  session.elapsed = elapsed;
  $('elapsed').textContent = timeLabel(elapsed);
  const evidence = session.lockedSide === 'auto' ? null : measured;
  const result = session.tracker.update(evidence, elapsed);
  if (result.phase === 'bottom' && session.phase !== 'bottom' && session.phase !== 'reposition') cue('bottom');
  session.phase = result.phase;
  signal(result.phase, evidence, state.streak);
  addRep(session, result.rep);
  if (elapsed >= 300) void endSession('The 5-minute session limit was reached.');
}

function loop(now, metadata) {
  state.request = 0;
  if (!state.source || state.finishing) return;
  try {
    if ((state.source === 'camera' || state.session) && state.runner) processFrame(now, metadata);
    if (state.source && !state.finishing) queueFrame();
  } catch {
    if (state.session) void endSession('Pose tracking stopped. Review the portion that was scanned.');
    else {
      closeInput();
      status('The pose tracker stopped. Open the camera again or try a local video.', true);
    }
  }
}

async function openCamera() {
  if (!state.scope || state.loading) return;
  if (!navigator.mediaDevices?.getUserMedia) {
    status('Camera access needs HTTPS or localhost. You can still choose a saved video.', true);
    return;
  }
  closeInput();
  resetCounter();
  const attempt = state.generation;
  state.loading = true;
  controls();
  status('Opening camera and loading the on-device tracker…');
  try {
    await getRunner();
    if (attempt !== state.generation) return;
    const stream = await navigator.mediaDevices.getUserMedia({
      audio: false, video: { facingMode: { ideal: state.facing }, width: { ideal: 960 }, height: { ideal: 540 } }
    });
    if (attempt !== state.generation || document.hidden) {
      stream.getTracks().forEach(track => track.stop());
      if (attempt === state.generation) closeInput();
      return;
    }
    state.stream = stream;
    state.source = 'camera';
    controls();
    video.srcObject = stream;
    await video.play();
    if (attempt !== state.generation) return;
    state.loading = false;
    stream.getVideoTracks().forEach(track => track.addEventListener('ended', () => {
      if (state.stream !== stream) return;
      if (state.session) void endSession('The camera disconnected.');
      else {
        closeInput();
        resetCounter();
        status('The camera disconnected. You can reopen it or choose a clip.', true);
      }
    }));
    controls();
    status('Keep the joints listed in Set setup in view. Start when framing is steady.');
    queueFrame();
  } catch (error) {
    if (attempt !== state.generation) return;
    closeInput();
    const denied = ['NotAllowedError', 'SecurityError'].includes(error.name);
    const missing = ['NotFoundError', 'NotReadableError', 'OverconstrainedError'].includes(error.name);
    status(denied ? 'Camera permission is blocked. Allow it in your browser or choose a saved video.' : missing ?
      'The camera is unavailable. Check other apps or choose a saved video.' :
      'The tracker could not open. Reload this page and try again.', true);
  }
}

function videoEvent(type) {
  return new Promise((resolve, reject) => {
    const events = new AbortController();
    const finish = error => {
      clearTimeout(timeout);
      events.abort();
      if (error) reject(error);
      else resolve();
    };
    const timeout = setTimeout(() => finish(new Error('The video did not become ready.')), 8000);
    video.addEventListener(type, () => finish(), { signal: events.signal });
    video.addEventListener('error', () => finish(new Error('Video format could not be decoded.')), { signal: events.signal });
  });
}

async function openClip(file) {
  if (!file || !state.scope || state.loading) return;
  if (file.size > 500 * 1024 * 1024) {
    status('Choose a video under 500 MB and 5 minutes.', true);
    return;
  }
  closeInput();
  resetCounter();
  const attempt = state.generation;
  state.loading = true;
  controls();
  status('Opening local video…');
  try {
    state.objectUrl = URL.createObjectURL(file);
    const loaded = videoEvent('loadeddata');
    video.src = state.objectUrl;
    await loaded;
    if (attempt !== state.generation) return;
    if (!video.videoWidth || !Number.isFinite(video.duration) || video.duration <= 0 || video.duration > 300) {
      throw new Error('Choose a video with a known duration of 5 minutes or less.');
    }
    state.source = 'clip';
    draw(null);
    state.loading = false;
    controls();
    status('Ready to analyze. Let the clip play through to finish the review.');
  } catch (error) {
    if (attempt !== state.generation) return;
    closeInput();
    status(`${error.message} Try a short MP4 or WebM clip.`, true);
  }
}

function setSession(config, source) {
  const exercise = $('exercise').value;
  const requested = $('side').value;
  const side = requested === 'auto' && source === 'camera' ? state.sample?.side || 'auto' : requested;
  state.session = {
    exercise, source, config, lockedSide: side, created: performance.now(), elapsed: 0,
    tracker: createTracker(exercise, config), reps: []
  };
  state.lastFrame = -1;
  if (source !== 'camera') resetCounter();
  else updateCount([]);
  state.report = null;
  state.workoutReportId = null;
  $('review').hidden = true;
  clearReplay();
  controls();
}

function beginRecording() {
  let stream;
  try {
    stream = canvas.captureStream(24);
    const mimeType = ['video/webm;codecs=vp8', 'video/webm', 'video/mp4'].find(type => MediaRecorder.isTypeSupported?.(type));
    const recorder = new MediaRecorder(stream, mimeType ? { mimeType } : undefined);
    const chunks = [];
    const done = new Promise(resolve => {
      recorder.addEventListener('dataavailable', event => {
        if (event.data.size) chunks.push(event.data);
      });
      recorder.addEventListener('stop', () => {
        stream.getTracks().forEach(track => track.stop());
        resolve(chunks.length ? new Blob(chunks, { type: recorder.mimeType }) : null);
      }, { once: true });
      recorder.addEventListener('error', () => {
        stream.getTracks().forEach(track => track.stop());
        resolve(null);
      }, { once: true });
    });
    recorder.start(500);
    state.record = { recorder, stream, done };
    controls();
    return true;
  } catch {
    stream?.getTracks().forEach(track => track.stop());
    return false;
  }
}

function stopRecording() {
  const capture = state.record;
  state.record = null;
  if (!capture) return Promise.resolve(null);
  try {
    if (capture.recorder.state !== 'inactive') capture.recorder.stop();
  } catch {
    capture.stream.getTracks().forEach(track => track.stop());
    return Promise.resolve(null);
  }
  return new Promise(resolve => {
    const timer = setTimeout(() => {
      capture.stream.getTracks().forEach(track => track.stop());
      resolve(null);
    }, 3000);
    capture.done.then(blob => {
      clearTimeout(timer);
      resolve(blob);
    });
  });
}

function startLive() {
  const config = targets();
  if (!config || state.streak < 3 || state.source !== 'camera') return;
  if (performance.now() - state.lastSampleAt > 500) {
    status('Wait for a fresh camera frame before starting.', true);
    return;
  }
  if ($('audio').checked) {
    try {
      const Audio = window.AudioContext || window.webkitAudioContext;
      if (Audio) {
        state.audio ??= new Audio();
        state.audio.resume().catch(() => {});
      }
    } catch { /* Continue with visual cues. */ }
  }
  setSession(config, 'camera');
  const wantsReplay = $('record').checked && globalThis.MediaRecorder && canvas.captureStream;
  const started = wantsReplay && beginRecording();
  status(wantsReplay && !started ? 'Recording is unavailable. Rep tracking is still running.' : 'Set in progress. The tracked side is locked.');
}

async function startClip() {
  const config = targets();
  if (!config || state.source !== 'clip' || state.loading || state.session) return;
  setSession(config, 'clip');
  status('Loading tracker and analyzing this clip on your device…');
  const attempt = state.generation;
  try {
    await getRunner();
    if (state.generation !== attempt || !state.session) return;
    if (video.currentTime !== 0) {
      const reset = videoEvent('seeked');
      video.currentTime = 0;
      await reset;
    }
    await video.play();
    if (state.generation !== attempt || !state.session) return;
    queueFrame();
    status('Analyzing clip in real time. Keep this tab visible.');
  } catch {
    if (!state.session || attempt !== state.generation) return;
    state.session = null;
    video.pause();
    controls();
    status('The clip could not play in the tracker. Try an MP4 or WebM, or use the camera.', true);
  }
}

async function endSession(message = 'Set finished.') {
  const session = state.session;
  if (!session || state.finishing) return;
  state.finishing = true;
  controls();
  cancelFrame();
  addRep(session, session.tracker.finish(session.elapsed));
  state.session = null;
  const clipUrl = session.source === 'clip' ? state.objectUrl : null;
  if (clipUrl) state.objectUrl = null;
  const recording = stopRecording();
  closeInput();
  const blob = await recording;
  state.finishing = false;
  const report = reportFor(session);
  state.report = report;
  if (state.workoutExercise === report.exercise && ['camera', 'clip'].includes(report.source)) state.workoutReportId = report.id;
  controls();
  $('phase').textContent = 'Set finished';
  $('signal').textContent = 'Source closed';
  $('signal').dataset.lost = 'false';
  $('angle').textContent = '–';
  status(message);
  state.replayUrl = blob ? URL.createObjectURL(blob) : clipUrl;
  state.replayName = blob ? `iron-honesty-replay.${blob.type.includes('mp4') ? 'mp4' : 'webm'}` : '';
  state.reviewingReplay = state.replayUrl ? report : null;
  renderReport(report);
}

function reportFor(session) {
  return {
    version: 1, id: crypto.randomUUID(), createdAt: new Date().toISOString(),
    exercise: session.exercise, source: session.source, targets: session.config,
    side: session.lockedSide, duration: session.elapsed, reps: session.reps,
    summary: summarize(session.reps)
  };
}

function hideReplay() {
  replay.pause();
  replay.removeAttribute('src');
  replay.load();
  $('replay').hidden = true;
}

function clearReplay() {
  hideReplay();
  if (state.replayUrl) URL.revokeObjectURL(state.replayUrl);
  state.replayUrl = null;
  state.replayName = '';
  state.reviewingReplay = null;
  $('current-replay').hidden = true;
}

function seekReplay(seconds) {
  if (!Number.isFinite(seconds) || !state.replayUrl || replay.readyState < 1) return;
  replay.pause();
  replay.currentTime = Math.max(0, Math.min(seconds, Number.isFinite(replay.duration) ? replay.duration : seconds));
}

function reportText(report) {
  const { counted, short, unverified } = report.summary;
  const source = { camera: 'live camera', clip: 'local clip', demo: 'synthetic sample' }[report.source];
  return `${EXERCISES[report.exercise].label} · ${source} · targets ${report.targets.bottom}° to ${report.targets.top}° · ${counted} counted, ${short} short range, ${unverified} unverified`;
}

function renderReport(report) {
  hideReplay();
  const url = state.reviewingReplay?.id === report.id ? state.replayUrl : null;
  const name = state.replayName;
  $('current-replay').hidden = !state.reviewingReplay || !!url;
  $('review').hidden = false;
  const { medianRange, medianDescent, medianAscent } = report.summary;
  const typical = [medianRange == null ? null : `range ${degrees(medianRange)}`,
    medianDescent == null ? null : `down ${duration(medianDescent)}`,
    medianAscent == null ? null : `up ${duration(medianAscent)}`].filter(Boolean);
  $('review-summary').textContent = reportText(report) + (typical.length ? ` · Median counted rep ${typical.join(', ')}` : '');
  $('review-tip').textContent = report.source === 'demo' ? 'This example uses generated pose measurements. Try a camera set or a clip to review your own reps.' :
    report.summary.unverified ? 'Unverified attempts had missing or incomplete evidence. Use the replay or adjust framing for the next set.' :
    'The table shows the measured angle and movement time for each observed attempt.';
  if (url) {
    state.replayUrl = url;
    state.replayName = name;
    replay.src = url;
    replay.playbackRate = 1;
    $('speed').value = '1';
    $('replay').hidden = false;
    const download = $('download-video');
    download.hidden = !name;
    if (name) {
      download.href = url;
      download.download = name;
    }
  }
  $('save').disabled = !state.scope || report.source === 'demo' || readHistory().some(item => item.id === report.id);
  const canApply = report.id === state.workoutReportId && report.summary.counted > 0 && report.summary.counted <= 1000;
  $('apply-workout').hidden = !canApply;
  $('apply-workout').disabled = state.applying;
  $('rep-rows').replaceChildren();
  if (!report.reps.length) {
    const cell = $('rep-rows').insertRow().insertCell();
    cell.colSpan = 5;
    cell.textContent = 'No attempts captured. Check framing and begin in the exercise’s starting position.';
  }
  for (const [index, rep] of report.reps.entries()) {
    const row = $('rep-rows').insertRow();
    const marker = row.insertCell();
    const stamp = timeLabel(rep.start);
    if (url) {
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = `${index + 1} · ${stamp}`;
      button.setAttribute('aria-label', `Replay attempt ${index + 1} at ${stamp}`);
      button.addEventListener('click', () => seekReplay(rep.start));
      marker.append(button);
    } else marker.textContent = `${index + 1} · ${stamp}`;
    const outcome = row.insertCell();
    outcome.dataset.outcome = rep.outcome;
    outcome.textContent = labels[rep.outcome];
    row.insertCell().textContent = `${degrees(rep.low)} / ${degrees(rep.high)}`;
    row.insertCell().textContent = `${duration(rep.descent)} / ${duration(rep.ascent)}`;
    row.insertCell().textContent = rep.note;
  }
  $('review-title').focus({ preventScroll: true });
  $('review').scrollIntoView({ block: 'nearest' });
}

function historyKey() {
  return `tta:iron-honesty:history:v1:${state.scope}`;
}

function isReport(report) {
  return report?.version === 1 && Object.hasOwn(EXERCISES, report.exercise) && typeof report.id === 'string' &&
    ['camera', 'clip'].includes(report.source) && Number.isFinite(Date.parse(report.createdAt)) && report.targets &&
    Number.isFinite(report.targets.top) && Number.isFinite(report.targets.bottom) && report.summary && Array.isArray(report.reps);
}

function readHistory() {
  if (!state.scope) return [];
  try {
    const entries = JSON.parse(localStorage.getItem(historyKey())) || [];
    return Array.isArray(entries) ? entries.filter(isReport).slice(0, 30) : [];
  } catch { return []; }
}

function writeHistory(entries) {
  try {
    localStorage.setItem(historyKey(), JSON.stringify(entries));
    renderHistory();
    return true;
  } catch {
    status('This browser could not save the summary. You can still download it.', true);
    return false;
  }
}

function renderHistory() {
  const list = $('history-list');
  list.replaceChildren();
  const entries = readHistory();
  if (!entries.length) {
    const item = document.createElement('li');
    item.textContent = 'No saved sets yet.';
    list.append(item);
  }
  for (const report of entries) {
    const item = document.createElement('li');
    const detail = document.createElement('div');
    const heading = document.createElement('strong');
    heading.textContent = EXERCISES[report.exercise].label;
    const info = document.createElement('span');
    info.textContent = ` · ${new Date(report.createdAt).toLocaleDateString()} · ${report.summary.counted} counted`;
    detail.append(heading, info);
    const actions = document.createElement('div');
    actions.className = 'buttons';
    const view = document.createElement('button');
    view.type = 'button';
    view.textContent = 'Open summary';
    view.addEventListener('click', () => {
      if (state.session || state.finishing) return;
      state.report = report;
      renderReport(report);
    });
    const remove = document.createElement('button');
    remove.type = 'button';
    remove.textContent = 'Remove';
    remove.setAttribute('aria-label', `Remove ${EXERCISES[report.exercise].label} summary from ${new Date(report.createdAt).toLocaleString()}`);
    remove.addEventListener('click', () => {
      if (writeHistory(readHistory().filter(item => item.id !== report.id)) && state.report?.id === report.id) $('save').disabled = false;
    });
    actions.append(view, remove);
    item.append(detail, actions);
    list.append(item);
  }
}

function downloadReport() {
  const blob = new Blob([JSON.stringify(state.report, null, 2)], { type: 'application/json' });
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement('a');
  anchor.href = url;
  anchor.download = `iron-honesty-${state.report.exercise}-${state.report.createdAt.slice(0, 10)}.json`;
  anchor.click();
  setTimeout(() => URL.revokeObjectURL(url), 5000);
}

function demoSet() {
  closeInput();
  resetCounter();
  $('exercise').value = 'squat';
  setExercise();
  setSession({ top: definition().top, bottom: definition().bottom }, 'demo');
  const session = state.session;
  session.lockedSide = 'left';
  const { top, bottom } = session.config;
  const frames = [
    [0, top + 5], [.45, top + 5], [1.35, bottom - 8], [1.6, bottom - 8], [2.5, top + 5], [2.95, top + 5],
    [3.75, bottom + 18], [4, bottom + 18], [4.8, top + 5], [5.25, top + 5],
    [5.8, top - 32], [5.81, null], [6.7, null], [6.75, top + 5], [7.15, top + 5]
  ];
  for (const [index, [start, angle]] of frames.entries()) {
    const next = frames[index + 1];
    if (!next) break;
    const [end, last] = next;
    for (let t = start; t < end; t += .04) {
      const portion = (t - start) / (end - start);
      const sample = angle === null ? null : { angle: last === null ? angle : angle + (last - angle) * portion, confidence: .99, side: 'left' };
      addRep(session, session.tracker.update(sample, t).rep);
    }
  }
  session.elapsed = frames.at(-1)[0];
  addRep(session, session.tracker.finish(session.elapsed));
  state.session = null;
  state.report = reportFor(session);
  controls();
  status('Sample complete. It uses generated measurements and leaves your camera off.');
  renderReport(state.report);
}

for (const [id, exercise] of Object.entries(EXERCISES)) $('exercise').add(new Option(exercise.label, id));
$('startup').hidden = true;
document.querySelector('.studio').hidden = false;
setExercise();
resetCounter();
if (embedded) {
  status('Connecting to your TTA Fitness Hub profile…');
  window.addEventListener('message', event => {
    if (event.source !== window.parent || event.origin !== location.origin) return;
    if (event.data?.type === 'iron-honesty:apply-rejected' && state.applying) {
      state.applying = false;
      $('apply-workout').disabled = false;
      $('review-tip').textContent = 'The workout set changed. Close this review and reopen Iron Honesty from the set.';
      return;
    }
    if (event.data?.type !== 'iron-honesty:context' || state.scope ||
      typeof event.data.profileId !== 'string' || !/^[\w-]{1,96}$/.test(event.data.profileId)) return;
    state.scope = `hub:${event.data.profileId}`;
    if (Object.hasOwn(EXERCISES, event.data.workoutSet?.exercise)) {
      state.workoutExercise = event.data.workoutSet.exercise;
      $('exercise').value = state.workoutExercise;
      const name = event.data.workoutSet.label;
      if (typeof name === 'string' && name.length <= 160) $('exercise').selectedOptions[0].textContent = name;
      setExercise();
    }
    status('Camera and clips are processed on this device.');
    controls();
    renderHistory();
  });
  window.parent.postMessage({ type: 'iron-honesty:ready' }, location.origin);
}
controls();
renderHistory();
$('exercise').addEventListener('change', setExercise);
$('side').addEventListener('change', () => { state.sample = null; state.streak = 0; controls(); });
$('audio').addEventListener('change', () => { if (!$('audio').checked) window.speechSynthesis?.cancel(); });
$('calibrate').addEventListener('click', () => {
  const measured = Math.round(state.sample?.angle);
  if (Number.isFinite(measured)) $('top').value = Math.min(180, Math.max(60, measured - 4));
});
$('enable').addEventListener('click', openCamera);
$('upload').addEventListener('change', event => {
  const file = event.currentTarget.files[0];
  event.currentTarget.value = '';
  void openClip(file);
});
$('start').addEventListener('click', startLive);
$('analyze').addEventListener('click', startClip);
$('end').addEventListener('click', () => void endSession());
$('demo').addEventListener('click', demoSet);
$('close-source').addEventListener('click', () => {
  closeInput();
  resetCounter();
  status('Source closed. Open the camera or choose another clip.');
});
$('mirror').addEventListener('click', event => {
  state.mirror = !state.mirror;
  event.currentTarget.setAttribute('aria-pressed', String(state.mirror));
  event.currentTarget.textContent = state.mirror ? 'Mirror on' : 'Mirror off';
});
$('flip').addEventListener('click', () => {
  state.facing = state.facing === 'user' ? 'environment' : 'user';
  state.mirror = state.facing === 'user';
  $('mirror').setAttribute('aria-pressed', String(state.mirror));
  $('mirror').textContent = state.mirror ? 'Mirror on' : 'Mirror off';
  void openCamera();
});
video.addEventListener('ended', () => { if (state.session?.source === 'clip') void endSession('Clip analysis complete.'); });
$('step-back').addEventListener('click', () => seekReplay(replay.currentTime - .1));
$('step-forward').addEventListener('click', () => seekReplay(replay.currentTime + .1));
$('speed').addEventListener('change', event => { replay.playbackRate = Number(event.currentTarget.value); });
$('save').addEventListener('click', () => {
  if (!state.report || state.report.source === 'demo') return;
  if (writeHistory([state.report, ...readHistory().filter(item => item.id !== state.report.id)].slice(0, 30))) {
    $('save').disabled = true;
    $('review-tip').textContent = 'Summary saved in this browser.';
  }
});
$('apply-workout').addEventListener('click', () => {
  const report = state.report;
  const counted = report?.summary.counted;
  if (!embedded || !state.workoutExercise || !state.workoutReportId || report?.id !== state.workoutReportId ||
    state.applying || !Number.isInteger(counted) || counted < 1 || counted > 1000) return;
  state.applying = true;
  $('apply-workout').disabled = true;
  window.parent.postMessage({ type: 'iron-honesty:apply', counted }, location.origin);
});
$('export').addEventListener('click', downloadReport);
$('copy').addEventListener('click', async () => {
  try {
    const report = state.report;
    const summary = `${reportText(report)}\n${report.reps.map((rep, index) => `${index + 1}. ${timeLabel(rep.start)} ${labels[rep.outcome]} · ${degrees(rep.low)}–${degrees(rep.high)} · ${rep.note}`).join('\n')}`;
    await navigator.clipboard.writeText(summary);
    $('review-tip').textContent = 'Coach summary copied.';
  } catch { $('review-tip').textContent = 'Clipboard access is unavailable. You can download the JSON summary.'; }
});
$('current-replay').addEventListener('click', () => {
  if (!state.reviewingReplay || state.session || state.finishing) return;
  state.report = state.reviewingReplay;
  renderReport(state.report);
});

document.addEventListener('visibilitychange', () => {
  if (!document.hidden) return;
  if (state.session) void endSession('Set ended when this tab was hidden.');
  else if (state.source === 'camera' || state.loading) {
    closeInput();
    resetCounter();
    status('Camera closed when this tab was hidden.');
  }
});
window.addEventListener('pagehide', () => {
  if (state.record?.recorder.state === 'recording') state.record.recorder.stop();
  state.record?.stream.getTracks().forEach(track => track.stop());
  state.session = null;
  closeInput();
  clearReplay();
  window.speechSynthesis?.cancel();
});
