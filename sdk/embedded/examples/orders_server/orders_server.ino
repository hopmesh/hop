// orders_server: the parts desk. A technician asks to reserve a part from this van's stock and gets
// 201 with what is left, or 409 when there is not enough.
//
// Flash it, open the serial monitor, and give the printed contact code and address to
// examples/orders_client (or the orders client of a Hop endpoint SDK). It holds one Wi-Fi TCP
// connection at a time.

#include <Arduino.h>
#include <Hop.h>
#include <WiFi.h>

#include <map>
#include <stdlib.h>
#include <string>
#include <vector>

#include <sys/time.h>
#include <time.h>

static const char *kWifiName = "PASTE_YOUR_WIFI_NAME_HERE";
static const char *kWifiPassword = "PASTE_YOUR_WIFI_PASSWORD_HERE";
static const uint16_t kPort = 9944;
static const size_t kMaxFrame = 64 * 1024;

static hop::Hop node;
static WiFiServer server(kPort);
static WiFiClient peer;
static uint64_t linkId = 0;
static bool linked = false;
static std::vector<uint8_t> received;

static std::map<std::string, int> stock = {{"belt-a42", 5}};
static std::map<std::string, std::string> placed; // order id -> answer, so a repeat reserves once

// The value after "key": in a flat JSON object. Use ArduinoJson for anything richer.
static std::string field(const std::string &json, const char *key) {
  size_t at = json.find("\"" + std::string(key) + "\"");
  at = at == std::string::npos ? at : json.find(':', at);
  at = at == std::string::npos ? at : json.find_first_not_of(": \"", at);
  return at == std::string::npos ? std::string()
                                 : json.substr(at, json.find_first_of("\",}", at) - at);
}

static hop::Reply reserve(const hop::ServiceRequest &request) {
  const std::string order = request.text();
  const std::string id = field(order, "id");
  const std::string part = field(order, "part");
  const int qty = atoi(field(order, "qty").c_str());
  if (id.empty() || part.empty() || qty <= 0) {
    return hop::Reply(400, "{\"error\":\"bad order\"}");
  }
  if (placed.count(id) == 0) {
    const int left = stock.count(part) ? stock[part] : 0;
    if (qty > left) {
      return hop::Reply(409, "{\"error\":\"only " + std::to_string(left) + " left\"}");
    }
    stock[part] = left - qty;
    placed[id] = "{\"part\":\"" + part + "\",\"qty\":" + std::to_string(qty) +
                 ",\"left\":" + std::to_string(stock[part]) + "}";
  }
  return hop::Reply(201, placed[id]);
}

static bool synchronizedUnixEpochMs(uint64_t &unix_epoch_ms) {
  struct tm time_info;
  struct timeval now;
  if (!getLocalTime(&time_info, 0) || gettimeofday(&now, nullptr) != 0) {
    return false;
  }
  unix_epoch_ms = static_cast<uint64_t>(now.tv_sec) * 1000ULL +
                  static_cast<uint64_t>(now.tv_usec) / 1000ULL;
  return true;
}

// Hop's TCP framing: a 4 byte big endian length, then one opaque frame.
static void sendFrame(uint64_t, const uint8_t *data, size_t len) {
  const uint8_t head[4] = {static_cast<uint8_t>(len >> 24), static_cast<uint8_t>(len >> 16),
                           static_cast<uint8_t>(len >> 8), static_cast<uint8_t>(len)};
  peer.write(head, sizeof(head));
  peer.write(data, len);
}

static void receiveFrames() {
  uint8_t chunk[512];
  while (peer.available() > 0) {
    const int n = peer.read(chunk, sizeof(chunk));
    if (n <= 0) {
      break;
    }
    received.insert(received.end(), chunk, chunk + n);
  }
  while (received.size() >= 4) {
    const size_t len = static_cast<size_t>(received[0]) << 24 |
                       static_cast<size_t>(received[1]) << 16 |
                       static_cast<size_t>(received[2]) << 8 | received[3];
    if (len > kMaxFrame) {
      peer.stop();
      return;
    }
    if (received.size() < 4 + len) {
      return;
    }
    node.bytesReceived(linkId, received.data() + 4, len);
    received.erase(received.begin(), received.begin() + 4 + len);
  }
}

void setup() {
  Serial.begin(115200);
  WiFi.begin(kWifiName, kWifiPassword);
  while (WiFi.status() != WL_CONNECTED) {
    delay(250);
  }
  configTime(0, 0, "pool.ntp.org", "time.cloudflare.com");

  if (!node.begin()) {
    Serial.println("Hop begin failed");
    return;
  }
  node.setUnixTimeProvider(synchronizedUnixEpochMs);
  node.onOutgoing(sendFrame);
  node.on("parts/orders", reserve);
  server.begin();

  Serial.print("address: ");
  Serial.print(WiFi.localIP());
  Serial.printf(":%u\n", static_cast<unsigned>(kPort));
  Serial.print("contact code: ");
  Serial.println(node.contactCode().c_str());
}

void loop() {
  node.tick(static_cast<uint32_t>(millis())); // handlers run inside tick()

  if (linked && !peer.connected()) {
    node.linkDown(linkId);
    peer.stop();
    linked = false;
  }
  if (!linked && node.ready()) {
    peer = server.available();
    if (peer) {
      received.clear();
      linked = node.linkUp(++linkId, hop::LinkRole::Acceptor) == hop::OperationStatus::Ok;
    }
  }
  if (linked) {
    receiveFrames();
  }
  delay(10);
}
