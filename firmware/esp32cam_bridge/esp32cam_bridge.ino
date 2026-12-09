/*
 * ESP32-CAM -> мост между Render-сервером и принтером Flashforge Adventurer 5M
 *  - держит WSS-соединение с сервером
 *  - по команде сервера делает HTTP-запросы к принтеру (порт 8898)
 *  - шлёт JPEG-кадры камеры, когда кто-то смотрит видео
 *  - принимает файл с сервера и стримит его в принтер (/uploadGcode)
 *
 * Плата: "AI Thinker ESP32-CAM", PSRAM: Enabled, Partition: "Huge APP" (3MB No OTA)
 * Библиотеки: "WebSockets" (Markus Sattler), "ArduinoJson" v7
 */
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <WebSocketsClient.h>
#include <ArduinoJson.h>
#include "esp_camera.h"
#include "config.h"

// ---- AI Thinker ESP32-CAM ----
#define PWDN_GPIO_NUM 32
#define RESET_GPIO_NUM -1
#define XCLK_GPIO_NUM 0
#define SIOD_GPIO_NUM 26
#define SIOC_GPIO_NUM 27
#define Y9_GPIO_NUM 35
#define Y8_GPIO_NUM 34
#define Y7_GPIO_NUM 39
#define Y6_GPIO_NUM 36
#define Y5_GPIO_NUM 21
#define Y4_GPIO_NUM 19
#define Y3_GPIO_NUM 18
#define Y2_GPIO_NUM 5
#define VSYNC_GPIO_NUM 25
#define HREF_GPIO_NUM 23
#define PCLK_GPIO_NUM 22

WebSocketsClient ws;
bool streamOn = false;
int streamFps = 4;
unsigned long lastFrameMs = 0;
bool wantSnap = false;
String pendingMsg;
bool hasPending = false;
unsigned long lastWsOk = 0;

bool initCamera() {
  camera_config_t c = {};
  c.ledc_channel = LEDC_CHANNEL_0;
  c.ledc_timer = LEDC_TIMER_0;
  c.pin_d0 = Y2_GPIO_NUM;
  c.pin_d1 = Y3_GPIO_NUM;
  c.pin_d2 = Y4_GPIO_NUM;
  c.pin_d3 = Y5_GPIO_NUM;
  c.pin_d4 = Y6_GPIO_NUM;
  c.pin_d5 = Y7_GPIO_NUM;
  c.pin_d6 = Y8_GPIO_NUM;
  c.pin_d7 = Y9_GPIO_NUM;
  c.pin_xclk = XCLK_GPIO_NUM;
  c.pin_pclk = PCLK_GPIO_NUM;
  c.pin_vsync = VSYNC_GPIO_NUM;
  c.pin_href = HREF_GPIO_NUM;
  c.pin_sccb_sda = SIOD_GPIO_NUM;
  c.pin_sccb_scl = SIOC_GPIO_NUM;
  c.pin_pwdn = PWDN_GPIO_NUM;
  c.pin_reset = RESET_GPIO_NUM;
  c.xclk_freq_hz = 20000000;
  c.pixel_format = PIXFORMAT_JPEG;
  c.frame_size = FRAMESIZE_VGA;  // 640x480; для экономии трафика можно FRAMESIZE_QVGA
  c.jpeg_quality = 12;           // 10 лучше, 15 меньше по размеру
  c.fb_count = 2;
  c.fb_location = CAMERA_FB_IN_PSRAM;
  c.grab_mode = CAMERA_GRAB_LATEST;
  return esp_camera_init(&c) == ESP_OK;
}

void sendJson(JsonDocument& d) {
  String s;
  serializeJson(d, s);
  ws.sendTXT(s);
}

void sendFrame(bool snap) {
  if (snap) esp_camera_fb_return(esp_camera_fb_get());  // выбросить возможный старый кадр
  camera_fb_t* fb = esp_camera_fb_get();
  if (!fb) return;
  if (snap) ws.sendTXT("{\"type\":\"snap\"}");
  ws.sendBIN(fb->buf, fb->len);
  esp_camera_fb_return(fb);
}

void sendResp(const String& id, int status, const String& body) {
  JsonDocument r;
  r["type"] = "resp";
  r["id"] = id;
  r["status"] = status;
  r["body"] = body;
  sendJson(r);
}

void sendProgress(const String& id, uint32_t sent, uint32_t total) {
  JsonDocument r;
  r["type"] = "upload_progress";
  r["id"] = id;
  r["sent"] = sent;
  r["total"] = total;
  sendJson(r);
}

void sendUploadDone(const String& id, bool ok, const String& msg) {
  JsonDocument r;
  r["type"] = "upload_done";
  r["id"] = id;
  r["ok"] = ok;
  r["msg"] = msg;
  sendJson(r);
}

// ---------- запрос к принтеру ----------
void doPrinterPost(JsonDocument& d) {
  String id = d["id"] | "";
  String path = d["path"] | "/detail";
  String body;
  serializeJson(d["body"], body);

  HTTPClient http;
  http.setTimeout(8000);
  http.begin(String("http://") + PRINTER_IP + ":8898" + path);
  http.addHeader("Content-Type", "application/json");
  int code = http.POST(body);
  String resp = code > 0 ? http.getString() : String("");
  http.end();
  sendResp(id, code, resp);
}

// ---------- загрузка файла: Render -> ESP32 -> принтер ----------
void doUpload(JsonDocument& d) {
  String id = d["id"] | "";
  String name = d["name"] | "file.gcode";
  uint32_t size = d["size"] | 0;
  String dl = d["download"] | "";
  String hdr;
  for (JsonPair kv : d["headers"].as<JsonObject>()) {
    hdr += String(kv.key().c_str()) + ": " + kv.value().as<String>() + "\r\n";
  }

  // 1) скачиваем с Render (поток)
  WiFiClientSecure sec;
  sec.setInsecure();
  HTTPClient http;
  http.useHTTP10(true);
  http.setTimeout(15000);
  if (!http.begin(sec, SERVER_HOST, 443, dl, true)) {
    sendUploadDone(id, false, "не удалось открыть загрузку");
    return;
  }
  int code = http.GET();
  if (code != 200) {
    http.end();
    sendUploadDone(id, false, "сервер вернул HTTP " + String(code));
    return;
  }
  WiFiClient* src = http.getStreamPtr();

  // 2) открываем соединение с принтером
  WiFiClient pc;
  if (!pc.connect(PRINTER_IP, 8898)) {
    http.end();
    sendUploadDone(id, false, "нет связи с принтером");
    return;
  }

  String boundary = "----esp32bridge7MA4YWxk";
  String head = "--" + boundary + "\r\nContent-Disposition: form-data; name=\"gcodeFile\"; filename=\"" + name +
                "\"\r\nContent-Type: application/octet-stream\r\n\r\n";
  String tail = "\r\n--" + boundary + "--\r\n";
  uint32_t contentLen = head.length() + size + tail.length();

  pc.print(String("POST /uploadGcode HTTP/1.1\r\nHost: ") + PRINTER_IP + ":8898\r\n" + hdr +
           "Content-Type: multipart/form-data; boundary=" + boundary + "\r\nContent-Length: " + String(contentLen) +
           "\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n");

  // ждём "100 Continue" (если принтер не пришлёт — через 3 с отправляем всё равно)
  unsigned long t0 = millis();
  while (!pc.available() && millis() - t0 < 3000) {
    ws.loop();
    delay(10);
  }
  if (pc.available()) {
    String line = pc.readStringUntil('\n');
    if (line.indexOf(" 100") < 0) {  // принтер сразу ответил ошибкой
      String rest = pc.readString();
      pc.stop();
      http.end();
      sendUploadDone(id, false, "принтер: " + line + rest);
      return;
    }
    pc.readStringUntil('\n');  // пустая строка после 100 Continue
  }

  // 3) гоним данные
  pc.print(head);
  uint8_t* buf = (uint8_t*)malloc(4096);
  if (!buf) {
    pc.stop();
    http.end();
    sendUploadDone(id, false, "нет памяти");
    return;
  }
  uint32_t sent = 0;
  unsigned long lastData = millis(), lastProg = 0;
  bool ok = true;
  String err;

  while (sent < size) {
    int avail = src->available();
    if (avail <= 0) {
      if (!src->connected()) { ok = false; err = "загрузка с сервера оборвалась"; break; }
      if (millis() - lastData > 20000) { ok = false; err = "сервер долго молчит"; break; }
      ws.loop();
      delay(2);
      continue;
    }
    uint32_t want = min((uint32_t)min(avail, 4096), size - sent);
    int n = src->readBytes(buf, want);
    if (n <= 0) continue;
    lastData = millis();

    int off = 0;
    unsigned long wt = millis();
    while (off < n) {
      int w = pc.write(buf + off, n - off);
      if (w > 0) {
        off += w;
        wt = millis();
      } else {
        if (millis() - wt > 15000) { ok = false; err = "принтер перестал принимать данные"; break; }
        ws.loop();
        delay(2);
      }
    }
    if (!ok) break;
    sent += n;
    if (millis() - lastProg > 1500) {
      lastProg = millis();
      sendProgress(id, sent, size);
      ws.loop();
    }
  }
  free(buf);

  String resp;
  if (ok) {
    pc.print(tail);
    sendProgress(id, size, size);
    t0 = millis();
    while (millis() - t0 < 30000 && (pc.connected() || pc.available())) {
      while (pc.available()) resp += (char)pc.read();
      ws.loop();
      if (resp.indexOf("\r\n\r\n") >= 0 && resp.indexOf('}') >= 0) break;
      delay(20);
    }
    String flat = resp;
    flat.replace(" ", "");
    if (flat.indexOf("\"code\":0") >= 0) {
      err = "";
    } else {
      ok = false;
      err = "принтер ответил: " + resp.substring(0, 200);
    }
  }
  pc.stop();
  http.end();
  sendUploadDone(id, ok, err);
}

// ---------- WebSocket ----------
void onWsEvent(WStype_t type, uint8_t* payload, size_t length) {
  switch (type) {
    case WStype_CONNECTED: {
      lastWsOk = millis();
      JsonDocument d;
      d["type"] = "hello";
      d["ip"] = WiFi.localIP().toString();
      d["rssi"] = WiFi.RSSI();
      d["fw"] = "1.0";
      sendJson(d);
      break;
    }
    case WStype_DISCONNECTED:
      streamOn = false;
      break;
    case WStype_TEXT: {
      lastWsOk = millis();
      JsonDocument d;
      if (deserializeJson(d, payload, length)) break;
      String t = d["type"] | "";
      if (t == "stream") {
        streamOn = d["on"] | false;
        streamFps = constrain((int)(d["fps"] | 4), 1, 15);
      } else if (t == "snap") {
        wantSnap = true;
      } else if (t == "printer_post" || t == "upload") {
        if (hasPending) {
          sendResp(d["id"] | "", -1, "busy");
        } else {
          pendingMsg = String((const char*)payload);
          hasPending = true;
        }
      }
      break;
    }
    default:
      break;
  }
}

void handlePending() {
  JsonDocument d;
  DeserializationError e = deserializeJson(d, pendingMsg);
  if (!e) {
    String t = d["type"] | "";
    if (t == "printer_post") doPrinterPost(d);
    else if (t == "upload") doUpload(d);
  }
  pendingMsg = "";
  hasPending = false;
}

void setup() {
  Serial.begin(115200);
  if (!initCamera()) {
    Serial.println("Камера не запустилась, перезагрузка...");
    delay(3000);
    ESP.restart();
  }
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  WiFi.begin(WIFI_SSID, WIFI_PASS);
  unsigned long t0 = millis();
  while (WiFi.status() != WL_CONNECTED) {
    delay(300);
    if (millis() - t0 > 30000) ESP.restart();
  }
  Serial.print("WiFi OK, IP: ");
  Serial.println(WiFi.localIP());

  ws.beginSSL(SERVER_HOST, 443, "/device?token=" DEVICE_TOKEN);
  ws.onEvent(onWsEvent);
  ws.setReconnectInterval(5000);
  ws.enableHeartbeat(20000, 5000, 3);
  lastWsOk = millis();
}

void loop() {
  ws.loop();

  if (WiFi.status() != WL_CONNECTED) {
    static unsigned long t = 0;
    if (millis() - t > 10000) { t = millis(); WiFi.reconnect(); }
    return;
  }

  if (ws.isConnected()) {
    lastWsOk = millis();
    if (hasPending) handlePending();
    if (wantSnap) { wantSnap = false; sendFrame(true); }
    if (streamOn && millis() - lastFrameMs >= 1000UL / streamFps) {
      lastFrameMs = millis();
      sendFrame(false);
    }
  } else if (millis() - lastWsOk > 15UL * 60UL * 1000UL) {
    ESP.restart();  // сервер недоступен очень долго — перезагрузка
  }
}
