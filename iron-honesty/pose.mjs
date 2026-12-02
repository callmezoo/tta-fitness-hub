export async function loadPose() {
  const { FilesetResolver, PoseLandmarker } = await import('./vendor/vision_bundle.mjs');
  const wasmRoot = new URL('./vendor/wasm', import.meta.url).href;
  const modelAssetPath = new URL('./vendor/pose_landmarker_lite.task', import.meta.url).href;
  const files = await FilesetResolver.forVisionTasks(wasmRoot);
  const landmarker = await PoseLandmarker.createFromOptions(files, {
    baseOptions: { modelAssetPath, delegate: 'CPU' },
    runningMode: 'VIDEO',
    numPoses: 1,
    minPoseDetectionConfidence: 0.55,
    minTrackingConfidence: 0.55,
    minPosePresenceConfidence: 0.55
  });
  let previousInput = -1;
  let previousFrame = -1;
  let offset = 0;
  let closed = false;

  return {
    detect(video, timeMilliseconds) {
      if (closed) return null;
      const input = Math.max(0, Math.round(Number.isFinite(timeMilliseconds) ? timeMilliseconds : performance.now()));
      // MediaPipe needs increasing timestamps even when the video's timeline restarts.
      if (input < previousInput) offset = previousFrame + 1 - input;
      const frame = Math.max(input + offset, previousFrame + 1);
      previousInput = input;
      previousFrame = frame;
      return landmarker.detectForVideo(video, frame).landmarks[0] ?? null;
    },
    close() {
      if (closed) return;
      closed = true;
      landmarker.close();
    }
  };
}
