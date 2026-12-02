const landmarksBySide = {
  left: { shoulder: 11, elbow: 13, wrist: 15, hip: 23, knee: 25, ankle: 27 },
  right: { shoulder: 12, elbow: 14, wrist: 16, hip: 24, knee: 26, ankle: 28 }
};

const exercises = {
  squat: {
    label: 'Back squat',
    angleLabel: 'Knee angle',
    setup: 'Film from the side at hip height. Keep your shoulder, hip, knee and ankle on the camera side in view.',
    top: 162,
    bottom: 100,
    joints: ['hip', 'knee', 'ankle'],
    frame: ['shoulder'],
    start: 'top'
  },
  deadlift: {
    label: 'Deadlift',
    angleLabel: 'Hip angle',
    setup: 'Film from the side at hip height. Begin at the floor and keep your shoulder, hip and knee visible through lockout.',
    top: 164,
    bottom: 110,
    joints: ['shoulder', 'hip', 'knee'],
    frame: [],
    start: 'bottom'
  },
  lunge: {
    label: 'Reverse lunge',
    angleLabel: 'Front knee angle',
    setup: 'Film from the side. Keep the camera-side leg planted in front, or select the planted leg before starting.',
    top: 160,
    bottom: 105,
    joints: ['hip', 'knee', 'ankle'],
    frame: ['shoulder'],
    start: 'top'
  },
  pushup: {
    label: 'Push-up',
    angleLabel: 'Elbow angle',
    setup: 'Film from the side near floor level. Keep your wrist, elbow, shoulder and hip visible throughout the rep.',
    top: 155,
    bottom: 100,
    joints: ['shoulder', 'elbow', 'wrist'],
    frame: ['hip'],
    start: 'top'
  },
  press: {
    label: 'Overhead press',
    angleLabel: 'Elbow angle',
    setup: 'Film from the side. Keep the working shoulder, elbow and wrist visible, with room above the hand at the top.',
    top: 155,
    bottom: 105,
    joints: ['shoulder', 'elbow', 'wrist'],
    frame: ['hip'],
    start: 'bottom'
  }
};

export const EXERCISES = Object.freeze(Object.fromEntries(
  Object.entries(exercises).map(([id, definition]) => [
    id,
    Object.freeze({ ...definition, joints: Object.freeze(definition.joints), frame: Object.freeze(definition.frame) })
  ])
));

const minConfidence = 0.58;
const boundaryHold = 0.055;
const sampleGap = 0.4;
const visibilityGap = 0.23;
const leaveAngle = 8;
const returnAngle = 10;
const anchorMargin = 16;

function pointFor(landmarks, index, width, height) {
  const point = landmarks[index];
  if (!point || !Number.isFinite(point.x) || !Number.isFinite(point.y)
    || point.x < 0.01 || point.x > 0.99 || point.y < 0.01 || point.y > 0.99) return null;
  const confidence = Math.min(point.visibility ?? 1, point.presence ?? 1, 1);
  return confidence >= minConfidence ? { x: point.x * width, y: point.y * height, confidence } : null;
}

function angleAt(first, center, last, minLength) {
  const a = { x: first.x - center.x, y: first.y - center.y };
  const b = { x: last.x - center.x, y: last.y - center.y };
  const aLength = Math.hypot(a.x, a.y);
  const bLength = Math.hypot(b.x, b.y);
  if (aLength < minLength || bLength < minLength) return null;
  const cosine = (a.x * b.x + a.y * b.y) / (aLength * bLength);
  return Math.acos(Math.max(-1, Math.min(1, cosine))) * 180 / Math.PI;
}

function measureSide(landmarks, exercise, side, width, height) {
  const { joints, frame } = EXERCISES[exercise];
  const points = {};
  for (const joint of [...joints, ...frame]) {
    const point = pointFor(landmarks, landmarksBySide[side][joint], width, height);
    if (!point) return null;
    points[joint] = point;
  }
  const [first, center, last] = joints.map(joint => points[joint]);
  const angle = angleAt(first, center, last, Math.min(width, height) * 0.025);
  if (angle === null) return null;

  // Extension is only comparable when the arm is traveling overhead.
  const topValid = exercise !== 'press'
    || (points.wrist.y < points.elbow.y && points.elbow.y < points.shoulder.y);
  const bottomValid = exercise !== 'press'
    || (points.wrist.y < points.elbow.y && points.elbow.y >= points.shoulder.y - height * 0.035);
  if (exercise === 'pushup') {
    const horizontal = Math.abs(points.shoulder.x - points.hip.x);
    const vertical = Math.abs(points.shoulder.y - points.hip.y);
    if (horizontal < width * 0.04 || vertical > horizontal * 0.8) return null;
  }
  return {
    angle,
    confidence: Math.min(...Object.values(points).map(point => point.confidence)),
    side,
    topValid,
    bottomValid
  };
}

export function measurePose(landmarks, exercise, width, height, side = 'auto') {
  if (!landmarks || !Object.hasOwn(EXERCISES, exercise)
    || !Number.isFinite(width) || width <= 0 || !Number.isFinite(height) || height <= 0) return null;
  if (Object.hasOwn(landmarksBySide, side)) return measureSide(landmarks, exercise, side, width, height);
  if (side !== 'auto') return null;
  const left = measureSide(landmarks, exercise, 'left', width, height);
  const right = measureSide(landmarks, exercise, 'right', width, height);
  return right && (!left || right.confidence > left.confidence) ? right : left;
}

const round = (value, digits = 3) => Number(value.toFixed(digits));

function median(values) {
  if (!values.length) return null;
  const sorted = [...values].sort((first, second) => first - second);
  const middle = Math.floor(sorted.length / 2);
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
}

export function createTracker(exercise, targets = {}) {
  if (!Object.hasOwn(EXERCISES, exercise)) throw new RangeError('Unknown exercise');
  const profile = EXERCISES[exercise];
  const { top = profile.top, bottom = profile.bottom } = targets;
  if (!Number.isFinite(top) || !Number.isFinite(bottom) || top > 180 || bottom < 0 || top - bottom < 22) {
    throw new RangeError('Range targets must be at least 22 degrees apart and between 0 and 180 degrees');
  }

  const startsAtTop = profile.start === 'top';
  const minExcursion = Math.min(20, (top - bottom) * 0.47);
  const heldFrom = new Map();
  let samples = [];
  let phase = 'waiting';
  let anchor = null;
  let attempt = null;
  let lastTime = null;
  let lastSeen = null;
  let missingSince = null;
  let activeSide = null;

  function held(name, condition, time) {
    if (!condition) {
      heldFrom.delete(name);
      return false;
    }
    if (!heldFrom.has(name)) heldFrom.set(name, time);
    return time - heldFrom.get(name) >= boundaryHold;
  }

  function resetMotion() {
    anchor = null;
    attempt = null;
    phase = 'waiting';
    heldFrom.clear();
  }

  function markAnchor(angle, time, qualified) {
    anchor = { angle, time, qualified };
    phase = 'ready';
  }

  function startMotion(angle, time, side) {
    attempt = {
      start: anchor.time,
      low: Math.min(anchor.angle, angle),
      lowAt: angle <= anchor.angle ? time : anchor.time,
      high: Math.max(anchor.angle, angle),
      upPeak: startsAtTop ? null : angle,
      upPeakAt: startsAtTop ? null : time,
      upwardAt: startsAtTop ? null : anchor.time,
      turnLowAt: null,
      bottomObserved: !startsAtTop && anchor.qualified,
      side: side ?? null
    };
    phase = startsAtTop ? 'descending' : 'ascending';
    anchor = null;
  }

  function record(outcome, time, note) {
    const ascentEnd = outcome === 'short' && attempt.upPeakAt !== null ? attempt.upPeakAt : time;
    const rep = {
      outcome,
      start: round(attempt.start),
      end: round(time),
      low: round(attempt.low, 1),
      high: round(attempt.high, 1),
      range: round(attempt.high - attempt.low, 1),
      descent: attempt.turnLowAt === null ? null : round(attempt.turnLowAt - attempt.start),
      ascent: attempt.upwardAt === null ? null : round(ascentEnd - attempt.upwardAt),
      pause: attempt.turnLowAt === null ? null : round(attempt.upwardAt - attempt.turnLowAt),
      side: attempt.side,
      bottomObserved: attempt.bottomObserved,
      targets: { top, bottom },
      note
    };
    resetMotion();
    return rep;
  }

  function interrupt(time, note) {
    let rep = null;
    if (attempt && attempt.high - attempt.low >= minExcursion) rep = record('unverified', time, note);
    resetMotion();
    samples = [];
    return rep;
  }

  function readMotion(angle, time, side, topReady, bottomReady, lowSetup) {
    if (!attempt) {
      if (startsAtTop && topReady) markAnchor(angle, time, true);
      if (!startsAtTop && lowSetup) {
        const qualified = bottomReady || Boolean(anchor?.qualified);
        if (!anchor || angle <= anchor.angle + 1) markAnchor(Math.min(angle, anchor?.angle ?? angle), time, qualified);
        else if (bottomReady) anchor.qualified = true;
      }
      if (anchor && (startsAtTop ? angle <= top - leaveAngle : angle >= anchor.angle + leaveAngle)) {
        startMotion(angle, time, side);
      }
      return null;
    }

    attempt.high = Math.max(attempt.high, angle);
    if (angle < attempt.low) {
      attempt.low = angle;
      attempt.lowAt = time;
      if (phase !== 'ascending') attempt.upwardAt = null;
    }
    if (bottomReady) {
      attempt.bottomObserved = true;
      if (phase === 'descending') phase = 'bottom';
    }
    if (startsAtTop && phase !== 'ascending') {
      if (angle >= attempt.low + 3 && attempt.upwardAt === null) attempt.upwardAt = time;
      if (angle < attempt.low + 3) attempt.upwardAt = null;
      if (angle >= attempt.low + 7) {
        phase = 'ascending';
        attempt.upPeak = angle;
        attempt.upPeakAt = time;
        attempt.turnLowAt = attempt.lowAt;
      }
    }

    if (phase === 'ascending') {
      if (angle > attempt.upPeak) {
        attempt.upPeak = angle;
        attempt.upPeakAt = time;
      }
      const meaningful = attempt.high - attempt.low >= minExcursion;
      if (topReady) {
        const rep = meaningful ? record(
          attempt.bottomObserved ? 'counted' : 'short',
          time,
          attempt.bottomObserved ? 'Both range targets observed.' : 'Bottom target was not observed.'
        ) : null;
        if (!rep) resetMotion();
        if (startsAtTop) markAnchor(angle, time, true);
        return rep;
      }
      if (attempt.upPeak - attempt.low >= minExcursion && angle <= attempt.upPeak - returnAngle) {
        const rep = record('short', time, 'Top target was not observed before reversing direction.');
        if (!startsAtTop && lowSetup) markAnchor(angle, time, bottomReady);
        return rep;
      }
    }
    return null;
  }

  function update(sample, time) {
    if (!Number.isFinite(time) || time < 0 || (lastTime !== null && time <= lastTime)) {
      return { phase, tracking: false };
    }
    lastTime = time;
    let rep = null;
    if (lastSeen !== null && time - lastSeen > (missingSince === null ? sampleGap : visibilityGap)) {
      rep = interrupt(lastSeen, 'Tracking was interrupted before both range targets could be verified.');
      lastSeen = null;
      missingSince = null;
      activeSide = null;
    }
    const confidence = sample?.confidence ?? 1;
    const valid = sample && Number.isFinite(sample.angle) && sample.angle >= 0 && sample.angle <= 180
      && Number.isFinite(confidence) && confidence >= minConfidence && confidence <= 1;
    if (!valid) {
      missingSince ??= time;
      heldFrom.clear();
      if (!attempt) {
        anchor = null;
        phase = 'waiting';
      }
      return { phase: 'reposition', tracking: false, ...(rep && { rep }) };
    }
    if (sample.side && activeSide && sample.side !== activeSide) {
      rep ??= interrupt(lastSeen, 'The tracked side changed during the attempt.');
      resetMotion();
      samples = [];
    }
    activeSide = sample.side ?? activeSide;
    lastSeen = time;
    if (missingSince !== null) {
      samples = [];
      missingSince = null;
    }
    samples.push(sample.angle);
    if (samples.length > 3) samples.shift();
    const angle = median(samples);
    const topReady = held('top', sample.topValid !== false && angle >= top && sample.angle >= top, time);
    const bottomReady = held('bottom', sample.bottomValid !== false && angle <= bottom && sample.angle <= bottom, time);
    const lowSetup = held('low setup', sample.bottomValid !== false && angle <= bottom + anchorMargin, time);
    rep ??= readMotion(angle, time, activeSide, topReady, bottomReady, lowSetup);
    return { phase, tracking: true, angle: round(angle, 1), ...(rep && { rep }) };
  }

  function finish(time) {
    const end = Number.isFinite(time) ? Math.max(lastSeen ?? 0, time) : (lastSeen ?? 0);
    const rep = interrupt(lastSeen ?? end, 'Set ended before both range targets could be verified.');
    lastSeen = null;
    lastTime = null;
    missingSince = null;
    activeSide = null;
    return rep;
  }

  return { update, finish };
}

export function summarize(reps) {
  const counted = reps.filter(rep => rep.outcome === 'counted').length;
  const short = reps.filter(rep => rep.outcome === 'short').length;
  const unverified = reps.filter(rep => rep.outcome === 'unverified').length;
  const assessed = counted + short;
  const comparable = reps.filter(rep => rep.outcome === 'counted');
  const metric = field => {
    const value = median(comparable.map(rep => rep[field]).filter(Number.isFinite));
    return value === null ? null : round(value);
  };
  return {
    counted,
    short,
    unverified,
    assessed,
    total: assessed + unverified,
    completionRate: assessed ? counted / assessed : null,
    medianDescent: metric('descent'),
    medianAscent: metric('ascent'),
    medianRange: metric('range')
  };
}
