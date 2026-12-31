# TTA Fitness Hub — Gym Camera Setup Checklist (Automated Shot Log)

Single-camera basketball shot tracking lives or dies on **shutter speed**, **rim framing**, and **tripod stability**. Follow this checklist so automated make/miss accuracy stays high in real gyms and minimizes `needs_review` flags.

---

## 1. Camera Angle Presets

| Preset | Best For | Setup Notes |
| --- | --- | --- |
| **`wing_45` (Recommended)** | 5-spot shooting, catch-and-shoot, pull-ups, solo & small-group workouts | Mount on a tripod at a ~45° angle off the baseline/sideline intersection, **6–8 ft high**. Gives the clearest separation between net-cylinder drop (`MADE`) and front/back-rim rebound (`MISSED`), while keeping all 4 paint anchors visible for court homography. |
| **`baseline_rim`** | High-accuracy swish vs. front-rim depth checks, free throws | Mount 7–9 ft high behind the baseline (offset 10–15° so the backboard support post doesn't block the net). Great rim clarity; limited view of deep top-of-key releases. |
| **`top_key`** | Multi-shooter 5-spot spacing and full half-court zone charts | Mount from an elevated balcony/bleacher behind the 3PT arc. Watch for white/clear backboard glare behind the net cylinder. |
| **`handheld_pan`** | Quick phone clips without a tripod | Supported, but borderline rim touches automatically route to **`needs_review`** rather than guessing through pan blur. |

---

## 2. Frame Rate, Resolution & Shutter (Anti-Blur)

- **Frame rate:** **60 FPS** (minimum 30 FPS). At 30 FPS a fast jump shot travels ~1.2–1.6 ft per frame near the rim; **60 FPS doubles rim-plane samples** and cuts rattle/net-occlusion ambiguity dramatically.
- **Resolution:** **1080p** (4K is unnecessary and slows local MacBook Air inference without improving rim detection).
- **Shutter speed / Sports mode:** Aim for **1/250s – 1/500s** in bright gyms. On iPhone/Android, disable HDR/Cinematic mode and **tap-and-hold on the rim/court to lock AE/AF** so exposure doesn't pump when players walk past bright windows or gym banners.
- **Disable Digital Stabilization / Auto-Zoom** on tripods so the rim bounding box stays locked to the exact same pixels across the session.

---

## 3. Rim, Net & 4-Point Paint Framing

Check these four things before hitting Record:
1. **Headroom for high arcs:** Leave **at least 25% vertical headroom above the top of the backboard** so high-arc 3-pointers stay inside the frame at apex (required for parabolic arc verification).
2. **Unobstructed net cylinder:** Ensure the bottom of the net and ~2 ft below it are visible against a contrasting background (avoid aligning the white net directly over bright gym windows or white wall signage if you can shift the tripod 3–4 ft left or right).
3. **4 Paint Anchors visible:** Keep all 4 key corners in view (`Left Baseline Block`, `Right Baseline Block`, `Right FT Elbow`, `Left FT Elbow`) so the **4-Point Court Calibrator** maps every release to exact `court_x`, `court_y`, distance (ft), and zone (`paint`, `midrange`, `corner_3`, `wing_3`, `top_3`).
4. **Rim pixel size:** The rim should span at least **45–80 px wide** in a 1080p frame (avoid ultra-wide `0.5x` lenses if the rim shrinks below ~35 px).

---

## 4. Multi-Shooter & Jersey Attribution Tips

- **Solo workout:** Select the single athlete profile (`--athlete-id`) — attribution locks automatically at 95%+ confidence without needing jersey OCR.
- **Group workout:** Have athletes wear **distinct, high-contrast jersey numbers** (avoid everyone wearing identical practice reversible sides) and supply `--roster-json`. If two players overlap on a crowded putback or jersey digits are unreadable, the engine intentionally labels the shot **`team_or_unassigned`** so stats are never misassigned—Coach Z can reassign it in 1 tap in the Review Drawer.

---

## 5. Youth Athlete Privacy Guardrails

- Keep **Privacy Mode** set to **`local_only`** (default) or **`blurred_clip`**.
- Run the Python CV pipeline locally on MacBook Air (`Threat_Film_Bot.command` / `python3 -m shot_tracker.pipeline --youth --privacy local_only --retention none ...`), then import only the resulting `.json` or `.csv` telemetry file into **TTA Fitness Hub → Shot Log → AI Video & Review Queue**.
- When scrubbing clips in the browser Review Drawer, the local video file stays strictly inside your browser (`URL.createObjectURL`) and is **never uploaded** to cloud storage.
