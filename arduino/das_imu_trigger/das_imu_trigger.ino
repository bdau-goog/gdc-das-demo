/*
 * das_imu_trigger.ino
 * DAS CERAWeek Demo — Arduino UNO WiFi R2 IMU Event Trigger
 * ─────────────────────────────────────────────────────────────
 * Reads the onboard LSM6DS3 IMU and maps physical gestures to
 * DAS monitoring events published via MQTT to the CERAWeek stack.
 *
 * Board:     Arduino UNO WiFi Rev2 (ATmega4809 + ATWINC1510 + LSM6DS3)
 * Libraries: WiFiNINA, ArduinoMqttClient, Arduino_LSM6DS3, ArduinoJson v6
 *            (Install all four via Arduino Library Manager before compiling)
 *
 * ─── GESTURE MAPPING ─────────────────────────────────────────
 *  Z-axis rotation (|Gz| dominant, > GYRO_THRESHOLD_DPS):
 *      → microseismic_local, random monitoring well (VW1/VW2/VW4/VW5/GM1)
 *
 *  Y-axis rotation (|Gy| dominant, > GYRO_THRESHOLD_DPS):
 *      → microseismic_regional, well_id = FIELD (no specific well)
 *
 *  Shake / sharp impact (accel magnitude > ACCEL_THRESHOLD_G):
 *      → random pressure leak type, random injection well (CCS1/CCS2/CCS5)
 *
 * ─── LED STATES (onboard LED_BUILTIN, pin 13) ────────────────
 *  SOLID ON          = READY   — any gesture accepted
 *  FAST BLINK  4 Hz  = ACTIVE  — event live in the system now
 *  SLOW BLINK ~0.67Hz= COOLDOWN— safety buffer, will clear
 *  SLOW FLASH  0.5Hz = BOOT    — connecting to WiFi / MQTT
 *  RAPID 10 Hz       = ERROR   — IMU init failed, power cycle needed
 *
 *  Priority merge: if either event category is ACTIVE → ACTIVE blink.
 *  Only COOLDOWN blink if no ACTIVE events remain. SOLID only when both
 *  categories are fully clear.
 *
 * ─── PHYSICAL ORIENTATION ────────────────────────────────────
 *  Hold the board flat, component-side up, USB port horizontal.
 *  Gravity reads ~1.0g on the Z axis at rest. Tilting or mounting
 *  vertically will shift gesture axes.
 *
 * ─── TOKEN RETRIEVAL ─────────────────────────────────────────
 *  kubectl get secret das-security-token -n gdc-das-dev \
 *    -o jsonpath='{.data.token}' | base64 -d
 */

#include <WiFiNINA.h>
#include <ArduinoMqttClient.h>
#include <Arduino_LSM6DS3.h>
#include <ArduinoJson.h>

// ═══════════════════════════════════════════════════════════════
//  CONFIGURATION — edit these values before flashing
// ═══════════════════════════════════════════════════════════════

const char* WIFI_SSID   = "YOUR_WIFI_SSID";
const char* WIFI_PASS   = "YOUR_WIFI_PASSWORD";

const char* MQTT_BROKER = "<TF_MQTT_RELAY_IP>";  // External MQTT relay LoadBalancer IP (from Terraform)
const int   MQTT_PORT   = 8080;                  // 8080 bypasses firewalls that block 1883
const char* MQTT_TOPIC  = "demo/trigger";

const char* DAS_TOKEN   = "YOUR_DAS_SECURITY_TOKEN";


// ── Gesture thresholds ──────────────────────────────────────────
// Tuned for deliberate gestures — casual handling (pickup, set-down, handoff)
// should NOT trigger. Requires a committed snap/twist (160 dps) or firm
// downward jolt/shake (3.5g). 5-sample debounce = 100ms sustained gesture.
const float  GYRO_THRESHOLD_DPS   = 160.0f; // was 90 — requires sharp committed rotation
const float  ACCEL_THRESHOLD_G    = 3.0f;   // 3.0g: firm downward snap/tap — achievable but not accidental
const float  AXIS_DOMINANCE_RATIO = 2.5f;   // was 2.0 — cleaner single-axis separation

// ── Event durations ─────────────────────────────────────────────
// Changing these automatically adjusts the corresponding cooldown timers.
const int MICRO_DURATION_M = 1;   // microseismic events: 1 minute
const int LEAK_DURATION_M  = 2;   // pressure leak events: 2 minutes

// ── Derived timing (do not edit — driven by duration constants above) ─
const unsigned long MICRO_ACTIVE_MS  = (unsigned long)MICRO_DURATION_M * 60000UL;
const unsigned long LEAK_ACTIVE_MS   = (unsigned long)LEAK_DURATION_M  * 60000UL;
const unsigned long ACTIVE_BUFFER_MS = 20000UL;  // 20 s safety buffer after event window

// ═══════════════════════════════════════════════════════════════
//  WELL & EVENT POOLS
// ═══════════════════════════════════════════════════════════════

// Monitoring wells — source for microseismic_local events
const char* MONITORING_WELLS[] = { "VW1", "VW2", "VW4", "VW5", "GM1" };
const int   N_MONITORING       = 5;

// Injection wells — source for pressure leak events
const char* INJECTION_WELLS[]  = { "CCS1", "CCS2", "CCS5" };
const int   N_INJECTION        = 3;

// Pressure leak event type names (discrete ontology — no additions)
const char* LEAK_TYPES[]       = { "surface_casing_leak", "aquifer_breach", "packer_bypass" };
const int   N_LEAK_TYPES       = 3;

// ═══════════════════════════════════════════════════════════════
//  DEBOUNCE & TIMING CONSTANTS
// ═══════════════════════════════════════════════════════════════

// Gesture must be confirmed across this many consecutive IMU samples (rotational gestures)
// 5 samples at 50Hz = 100ms sustained — eliminates transient pickup spikes for wrist rotations
const int DEBOUNCE_SAMPLES = 5;  // was 2 (40ms) — now 100ms sustained

// Shake/impact debounce: impacts are inherently transient (20-40ms peak).
// A 5-sample (100ms) requirement makes shakes physically impossible to trigger.
// 2 samples = 40ms is correct for impact detection — rejects sensor noise but
// accepts a genuine sharp downward jolt or table tap.
const int DEBOUNCE_SHAKE_SAMPLES = 2;

// After a trigger fires, ignore all gestures for this duration
const unsigned long HOLD_OFF_MS  = 500UL;

// IMU polling interval (20 ms = 50 Hz)
const unsigned long IMU_INTERVAL_MS = 20UL;

// MQTT auto-reconnect retry interval (5 s)
const unsigned long MQTT_RETRY_MS = 5000UL;

// WiFi reconnect retry interval (15 s)
const unsigned long WIFI_RETRY_MS = 15000UL;

// Status heartbeat interval (10 s — prints WiFi+MQTT state to serial)
const unsigned long STATUS_PRINT_MS = 10000UL;

// ═══════════════════════════════════════════════════════════════
//  SERIAL LOGGING — non-blocking, safe on battery without USB
//
//  Serial.begin() is called but the sketch waits at most 2 seconds
//  for a USB host to enumerate. On battery with no host the timeout
//  expires silently, all LOG() calls become no-ops, and only the
//  LED provides operator feedback.
// ═══════════════════════════════════════════════════════════════

#define LOG(msg)   do { if (Serial) { Serial.println(msg);           } } while(0)
#define LOGF(...)  do { if (Serial) { Serial.print(__VA_ARGS__);     } } while(0)
#define LOGNL()    do { if (Serial) { Serial.println();              } } while(0)

// ═══════════════════════════════════════════════════════════════
//  STATE TYPES
// ═══════════════════════════════════════════════════════════════

enum CategoryState { CAT_READY, CAT_ACTIVE, CAT_COOLDOWN };

struct CategoryTimer {
  CategoryState    state;
  unsigned long    firedAt;    // millis() when trigger was sent
  unsigned long    activeMs;   // event active window in ms
};

enum LedMode { LED_BOOT, LED_READY, LED_ACTIVE, LED_COOLDOWN, LED_ERROR };

// ═══════════════════════════════════════════════════════════════
//  GLOBAL STATE
// ═══════════════════════════════════════════════════════════════

CategoryTimer microTimer = { CAT_READY, 0, MICRO_ACTIVE_MS };
CategoryTimer leakTimer  = { CAT_READY, 0, LEAK_ACTIVE_MS  };

int  debounceZ     = 0;
int  debounceY     = 0;
int  debounceShake = 0;

unsigned long lastImuMs         = 0;
unsigned long holdOffUntil      = 0;
unsigned long lastMqttRetryMs   = 0;
unsigned long lastWifiRetryMs   = 0;
unsigned long lastStatusPrintMs = 0;

LedMode       ledMode         = LED_BOOT;
bool          ledState        = false;
unsigned long ledLastToggleMs = 0;

WiFiClient  wifiClient;
MqttClient  mqttClient(wifiClient);

// ═══════════════════════════════════════════════════════════════
//  LED STATE MACHINE (non-blocking — uses millis() only)
// ═══════════════════════════════════════════════════════════════

void updateLedMode() {
  // Priority merge of both category states → target LED mode
  // Does not overwrite LED_BOOT or LED_ERROR
  if (ledMode == LED_ERROR || ledMode == LED_BOOT) return;

  if (microTimer.state == CAT_ACTIVE || leakTimer.state == CAT_ACTIVE) {
    ledMode = LED_ACTIVE;
  } else if (microTimer.state == CAT_COOLDOWN || leakTimer.state == CAT_COOLDOWN) {
    ledMode = LED_COOLDOWN;
  } else {
    ledMode = LED_READY;
  }
}

void driveLed() {
  unsigned long now = millis();

  // READY = solid ON, no blinking needed
  if (ledMode == LED_READY) {
    digitalWrite(LED_BUILTIN, HIGH);
    ledState = true;
    return;
  }

  // All other modes: blink at mode-specific period
  unsigned long onMs = 0, offMs = 0;
  switch (ledMode) {
    case LED_BOOT:
      onMs = 200;  offMs = 1800;  break;   // 0.5 Hz, single flash
    case LED_ACTIVE:
      onMs = 125;  offMs = 125;   break;   // 4 Hz fast blink
    case LED_COOLDOWN:
      onMs = 750;  offMs = 750;   break;   // ~0.67 Hz slow blink
    case LED_ERROR:
      onMs = 50;   offMs = 50;    break;   // 10 Hz rapid — halt error
    default:
      onMs = 500;  offMs = 500;   break;
  }

  unsigned long period = ledState ? onMs : offMs;
  if ((now - ledLastToggleMs) >= period) {
    ledState = !ledState;
    digitalWrite(LED_BUILTIN, ledState ? HIGH : LOW);
    ledLastToggleMs = now;
  }
}

// ═══════════════════════════════════════════════════════════════
//  CATEGORY TIMER — advance ACTIVE → COOLDOWN → READY
// ═══════════════════════════════════════════════════════════════

void advanceCategoryTimer(CategoryTimer& t, const char* name) {
  if (t.state == CAT_READY) return;

  unsigned long elapsed = millis() - t.firedAt;

  if (t.state == CAT_ACTIVE && elapsed >= t.activeMs) {
    t.state = CAT_COOLDOWN;
    LOGF(F("[STATE] ")); LOGF(name); LOG(F(" active window expired → COOLDOWN"));
  } else if (t.state == CAT_COOLDOWN && elapsed >= (t.activeMs + ACTIVE_BUFFER_MS)) {
    t.state = CAT_READY;
    LOGF(F("[STATE] ")); LOGF(name); LOG(F(" cooldown expired → READY"));
  }
}

// ═══════════════════════════════════════════════════════════════
//  INTENSITY MAPPING
//  Maps sensor reading linearly to [1.0, 2.5].
//  2.5 = IL EPA warning ceiling (ML 2.5 per physics engine constants).
// ═══════════════════════════════════════════════════════════════

float mapIntensity(float value, float minVal, float maxVal) {
  float mapped = 1.0f + (value - minVal) / (maxVal - minVal) * 1.5f;
  if (mapped < 1.0f) return 1.0f;
  if (mapped > 2.5f) return 2.5f;
  return mapped;
}

// ═══════════════════════════════════════════════════════════════
//  MQTT PUBLISH
// ═══════════════════════════════════════════════════════════════

bool publishEvent(const char* anomalyType, const char* wellId,
                  float intensity, int durationM) {
  if (!mqttClient.connected()) {
    LOG(F("[MQTT] Not connected — publish skipped"));
    return false;
  }

  // StaticJsonDocument on the stack — no heap allocation, safe on 6 KB SRAM
  StaticJsonDocument<256> doc;
  doc[F("well_id")]      = wellId;
  doc[F("anomaly_type")] = anomalyType;
  doc[F("intensity")]    = (float)((int)(intensity * 100 + 0.5f)) / 100.0f;
  doc[F("duration_m")]   = durationM;
  doc[F("token")]        = DAS_TOKEN;

  char buf[220];
  size_t len = serializeJson(doc, buf, sizeof(buf));
  if (len == 0) {
    LOG(F("[MQTT] JSON serialization failed"));
    return false;
  }

  // QoS 1 publish — broker acknowledges delivery
  mqttClient.beginMessage(MQTT_TOPIC, (unsigned long)len, false, 1);
  mqttClient.print(buf);
  int result = mqttClient.endMessage();

  if (result) {
    LOGF(F("[FIRE] ")); LOGF(anomalyType);
    LOGF(F(" → "));    LOGF(wellId);
    LOGF(F(" | intensity=")); LOGF(intensity, 2);
    LOGF(F(" | duration_m=")); LOGF(durationM);
    LOGNL();
  } else {
    LOG(F("[MQTT] endMessage() failed"));
  }
  return (result != 0);
}

// ═══════════════════════════════════════════════════════════════
//  GESTURE HANDLERS
// ═══════════════════════════════════════════════════════════════

void handleMicroseismicLocal(float peakDps) {
  if (microTimer.state != CAT_READY) {
    unsigned long elapsed   = millis() - microTimer.firedAt;
    unsigned long remaining = (microTimer.activeMs + ACTIVE_BUFFER_MS) - elapsed;
    LOGF(F("[BLOCK] micro cooldown: ")); LOGF(remaining / 1000); LOG(F("s"));
    return;
  }
  const char* well    = MONITORING_WELLS[random(N_MONITORING)];
  float       intensity = mapIntensity(peakDps, GYRO_THRESHOLD_DPS, 250.0f);

  if (publishEvent("microseismic_local", well, intensity, MICRO_DURATION_M)) {
    microTimer.state  = CAT_ACTIVE;
    microTimer.firedAt = millis();
    holdOffUntil      = millis() + HOLD_OFF_MS;
  }
}

void handleMicroseismicRegional(float peakDps) {
  if (microTimer.state != CAT_READY) {
    unsigned long elapsed   = millis() - microTimer.firedAt;
    unsigned long remaining = (microTimer.activeMs + ACTIVE_BUFFER_MS) - elapsed;
    LOGF(F("[BLOCK] micro cooldown: ")); LOGF(remaining / 1000); LOG(F("s"));
    return;
  }
  float intensity = mapIntensity(peakDps, GYRO_THRESHOLD_DPS, 250.0f);

  if (publishEvent("microseismic_regional", "FIELD", intensity, MICRO_DURATION_M)) {
    microTimer.state  = CAT_ACTIVE;
    microTimer.firedAt = millis();
    holdOffUntil      = millis() + HOLD_OFF_MS;
  }
}

void handlePressureLeak(float peakG) {
  if (leakTimer.state != CAT_READY) {
    unsigned long elapsed   = millis() - leakTimer.firedAt;
    unsigned long remaining = (leakTimer.activeMs + ACTIVE_BUFFER_MS) - elapsed;
    LOGF(F("[BLOCK] leak cooldown: ")); LOGF(remaining / 1000); LOG(F("s"));
    return;
  }
  const char* well      = INJECTION_WELLS[random(N_INJECTION)];
  const char* leakType  = LEAK_TYPES[random(N_LEAK_TYPES)];
  float       intensity = mapIntensity(peakG, ACCEL_THRESHOLD_G, 5.0f);

  if (publishEvent(leakType, well, intensity, LEAK_DURATION_M)) {
    leakTimer.state  = CAT_ACTIVE;
    leakTimer.firedAt = millis();
    holdOffUntil     = millis() + HOLD_OFF_MS;
  }
}

// ═══════════════════════════════════════════════════════════════
//  SETUP
// ═══════════════════════════════════════════════════════════════

void setup() {
  pinMode(LED_BUILTIN, OUTPUT);
  digitalWrite(LED_BUILTIN, LOW);

  // ── Serial (non-blocking) ───────────────────────────────────
  // Wait up to 2 s for USB host. On battery the timeout fires silently.
  Serial.begin(115200);
  {
    unsigned long t0 = millis();
    while (!Serial && (millis() - t0) < 2000UL) { /* spin */ }
  }

  LOG(F(""));
  LOG(F("═══════════════════════════════════════════"));
  LOG(F("  DAS IMU Trigger  —  Arduino UNO WiFi R2"));
  LOG(F("═══════════════════════════════════════════"));
  LOGF(F("  Micro: ")); LOGF(MICRO_DURATION_M); LOGF(F("m active + ")); LOGF(ACTIVE_BUFFER_MS/1000); LOG(F("s buffer"));
  LOGF(F("  Leak:  ")); LOGF(LEAK_DURATION_M);  LOGF(F("m active + ")); LOGF(ACTIVE_BUFFER_MS/1000); LOG(F("s buffer"));
  LOG(F(""));

  // ── Random seed from floating analog noise ──────────────────
  randomSeed(analogRead(A0));
  LOG(F("[INIT] Random seed: A0 noise"));

  // ── IMU init ────────────────────────────────────────────────
  // Hard halt on failure — power cycle required.
  if (!IMU.begin()) {
    LOG(F("[ERROR] LSM6DS3 IMU init FAILED — power cycle to recover"));
    ledMode = LED_ERROR;
    while (true) {
      driveLed();   // rapid 10 Hz blink — never returns
    }
  }
  LOG(F("[IMU ] LSM6DS3 OK"));
  LOGF(F("[IMU ] Accel ODR: ")); LOGF(IMU.accelerationSampleRate(), 0); LOG(F(" Hz"));
  LOGF(F("[IMU ] Gyro  ODR: ")); LOGF(IMU.gyroscopeSampleRate(),    0); LOG(F(" Hz"));

  // ── WiFi connect (blocking, BOOT LED) ───────────────────────
  ledMode = LED_BOOT;
  LOGF(F("[WIFI] Connecting to '")); LOGF(WIFI_SSID); LOG(F("'..."));
  WiFi.begin(WIFI_SSID, WIFI_PASS);
  while (WiFi.status() != WL_CONNECTED) {
    updateLedMode();
    driveLed();
    delay(50);
  }
  LOGF(F("[WIFI] Connected. IP: ")); LOG(WiFi.localIP());

  // ── MQTT connect ────────────────────────────────────────────
  // Unique client ID per boot avoids ghost-session collisions on broker.
  String clientId = String(F("das-imu-")) + String(millis());
  mqttClient.setId(clientId);
  // NOTE: do NOT call setKeepAliveInterval() — library default (60s) works correctly.
  // Passing a raw integer is interpreted as milliseconds by some versions of
  // ArduinoMqttClient, causing keepalive=0 in the CONNECT packet and immediate
  // PINGREQ timeout disconnects.

  LOGF(F("[MQTT] Connecting to ")); LOGF(MQTT_BROKER); LOGF(F(":")); LOG(MQTT_PORT);
  while (!mqttClient.connect(MQTT_BROKER, MQTT_PORT)) {
    LOG(F("[MQTT] Connect failed — retrying in 2s"));
    driveLed();
    delay(2000);
  }
  LOG(F("[MQTT] Connected."));

  // ── Ready ───────────────────────────────────────────────────
  ledMode = LED_READY;
  LOG(F(""));
  LOG(F("[READY] Awaiting gestures:"));
  LOG(F("  Rotate Z → microseismic_local  (monitoring well)"));
  LOG(F("  Rotate Y → microseismic_regional (FIELD)"));
  LOG(F("  Shake    → pressure leak (injection well)"));
  LOG(F(""));
}

// ═══════════════════════════════════════════════════════════════
//  MAIN LOOP
// ═══════════════════════════════════════════════════════════════

void loop() {
  unsigned long now = millis();

  // ── 1. MQTT keepalive ──────────────────────────────────────
  // Must be called every loop to service broker PINGREQ/PINGRESP.
  // Without this the broker closes the connection after keepalive timeout.
  mqttClient.poll();

  // ── 2. WiFi watchdog — reconnect if dropped ────────────────
  // NOTE: ATWINC1510 (UNO WiFi R2) supports 2.4 GHz only.
  // If WiFi drops, MQTT is also implicitly broken — reconnect WiFi first.
  if (WiFi.status() != WL_CONNECTED) {
    if ((now - lastWifiRetryMs) >= WIFI_RETRY_MS) {
      lastWifiRetryMs = now;
      LOG(F("[WIFI] Connection lost — reconnecting..."));
      WiFi.begin(WIFI_SSID, WIFI_PASS);
    }
  }

  // ── 3. MQTT auto-reconnect (only when WiFi is up) ──────────
  // stop() clears any half-open TCP socket before attempting a fresh connect.
  // Without this, connect() on a stale socket returns success but the
  // PINGREQ exchange then fails, causing an immediate disconnect.
  if (WiFi.status() == WL_CONNECTED && !mqttClient.connected()) {
    if ((now - lastMqttRetryMs) >= MQTT_RETRY_MS) {
      lastMqttRetryMs = now;
      LOG(F("[MQTT] Reconnecting..."));
      mqttClient.stop();                              // clear stale TCP socket
      mqttClient.connect(MQTT_BROKER, MQTT_PORT);
    }
  }

  // ── 4. Status heartbeat (every 10 s) ───────────────────────
  // Prints current WiFi+MQTT state so USB-connected serial monitor
  // shows live status even when attached after boot.
  if ((now - lastStatusPrintMs) >= STATUS_PRINT_MS) {
    lastStatusPrintMs = now;
    bool wifiUp = (WiFi.status() == WL_CONNECTED);
    bool mqttUp = mqttClient.connected();
    LOGF(F("[STATUS] WiFi:")); LOGF(wifiUp ? F("UP") : F("DOWN"));
    if (wifiUp) { LOGF(F(" IP:")); LOGF(WiFi.localIP()); }
    LOGF(F(" | MQTT:")); LOGF(mqttUp ? F("UP") : F("DOWN"));
    LOGF(F(" | micro:")); LOGF(microTimer.state == CAT_READY ? F("READY") : (microTimer.state == CAT_ACTIVE ? F("ACTIVE") : F("COOLDOWN")));
    LOGF(F(" | leak:"));  LOGF(leakTimer.state  == CAT_READY ? F("READY") : (leakTimer.state  == CAT_ACTIVE ? F("ACTIVE") : F("COOLDOWN")));
    LOGNL();
  }

  // ── 5. Advance category timers ─────────────────────────────
  advanceCategoryTimer(microTimer, "micro");
  advanceCategoryTimer(leakTimer,  "leak ");

  // ── 6. Update and drive LED (non-blocking) ─────────────────
  updateLedMode();
  driveLed();

  // ── 7. IMU sample gate — 50 Hz ────────────────────────────
  if ((now - lastImuMs) < IMU_INTERVAL_MS) return;
  lastImuMs = now;

  // ── 8. Gesture hold-off window ─────────────────────────────
  if (now < holdOffUntil) return;

  // ── 9. Check IMU data availability (prevents stale re-reads) ─
  if (!IMU.accelerationAvailable() || !IMU.gyroscopeAvailable()) return;

  float ax, ay, az, gx, gy, gz;
  IMU.readAcceleration(ax, ay, az);
  IMU.readGyroscope(gx, gy, gz);

  // ── 10. Log raw readings every ~2 s (reduces serial flood) ─
  static int logTick = 0;
  if (++logTick >= 100) {
    logTick = 0;
    LOGF(F("[IMU ] ax=")); LOGF(ax, 2);
    LOGF(F(" ay="));       LOGF(ay, 2);
    LOGF(F(" az="));       LOGF(az, 2);
    LOGF(F(" | gx="));     LOGF(gx, 1);
    LOGF(F(" gy="));       LOGF(gy, 1);
    LOGF(F(" gz="));       LOGF(gz, 1);
    LOGNL();
  }

  // ── 11. Compute total shake magnitude (gravity-compensated Z)
  float accelMag = sqrt(ax*ax + ay*ay + (az - 1.0f)*(az - 1.0f));

  // ── 12. Absolute gyro values ────────────────────────────────
  float absGx = fabs(gx), absGy = fabs(gy), absGz = fabs(gz);

  // ── SHAKE / IMPACT (pressure leak) ─────────────────────────
  // Evaluated first — a vigorous shake will also spin the gyro,
  // but acceleration magnitude is the primary classifier here.
  if (accelMag > ACCEL_THRESHOLD_G) {
    debounceShake++;
    debounceZ = 0;
    debounceY = 0;
    // Use DEBOUNCE_SHAKE_SAMPLES (2 = 40ms) not DEBOUNCE_SAMPLES (5 = 100ms).
    // Impacts are transient by nature — a 100ms sustained >3g requirement is
    // physically impossible for a normal handheld jolt.
    if (debounceShake >= DEBOUNCE_SHAKE_SAMPLES) {
      debounceShake = 0;
      LOGF(F("[GES ] Shake ")); LOGF(accelMag, 2); LOG(F("g → PRESSURE LEAK"));
      handlePressureLeak(accelMag);
    }
    return;
  }
  debounceShake = 0;

  // ── Z-AXIS ROTATION (microseismic_local) ───────────────────
  // Z must exceed threshold AND be dominant over both X and Y.
  if (absGz > GYRO_THRESHOLD_DPS            &&
      absGz >= absGy * AXIS_DOMINANCE_RATIO &&
      absGz >= absGx * AXIS_DOMINANCE_RATIO) {
    debounceZ++;
    debounceY = 0;
    if (debounceZ >= DEBOUNCE_SAMPLES) {
      debounceZ = 0;
      LOGF(F("[GES ] Z-rot ")); LOGF(gz, 1); LOG(F(" dps → LOCAL MICRO"));
      handleMicroseismicLocal(absGz);
    }
  }
  // ── Y-AXIS ROTATION (microseismic_regional) ────────────────
  // Y must exceed threshold AND be dominant over both X and Z.
  else if (absGy > GYRO_THRESHOLD_DPS          &&
           absGy >= absGz * AXIS_DOMINANCE_RATIO &&
           absGy >= absGx * AXIS_DOMINANCE_RATIO) {
    debounceY++;
    debounceZ = 0;
    if (debounceY >= DEBOUNCE_SAMPLES) {
      debounceY = 0;
      LOGF(F("[GES ] Y-rot ")); LOGF(gy, 1); LOG(F(" dps → REGIONAL MICRO"));
      handleMicroseismicRegional(absGy);
    }
  }
  // ── No dominant gesture ─────────────────────────────────────
  else {
    debounceZ = 0;
    debounceY = 0;
  }
}
