// orders_client: a technician reserving belts from the parts desk (examples/orders_server, or the
// orders server of a Hop endpoint SDK). It sends two orders and prints:
//
//   201 reserved 2 x belt-a42, 3 left
//   409 only 3 left
//
// Paste the server's contact code and IP address below.

#include <Arduino.h>
#include <Hop.h>
#include <WiFi.h>

#include <string>
#include <vector>

#include <sys/time.h>
#include <time.h>

static const char *kWifiName = "PASTE_YOUR_WIFI_NAME_HERE";
static const char *kWifiPassword = "PASTE_YOUR_WIFI_PASSWORD_HERE";
static const char *kServerCode = "PASTE_THE_SERVER_CONTACT_CODE_HERE";
static const char *kServerHost = "192.168.1.20";
static const uint16_t kServerPort = 9944;
static const size_t kMaxFrame = 64 * 1024;

static hop::Hop node;
static WiFiClient peer;
static uint64_t linkId = 0;
static bool linked = false;
static bool ordered = false;
static std::vector<uint8_t> received;

// The value after "key": in a flat JSON object. Use ArduinoJson for anything richer.
static std::string field(const std::string &json, const char *key) {
  size_t at = json.find("\"" + std::string(key) + "\"");
  at = at == std::string::npos ? at : json.find(':', at);
  at = at == std::string::npos ? at : json.find_first_not_of(": \"", at);
  return at == std::string::npos ? std::string()
                                 : json.substr(at, json.find_first_of("\",}", at) - at);
}

static void print(const hop::ServiceResponse &response) {
  const std::string answer = response.text();
  const unsigned status = response.status;
  if (status == 201) {
    Serial.printf("%u reserved %s x %s, %s left\n", status, field(answer, "qty").c_str(),
                  field(answer, "part").c_str(), field(answer, "left").c_str());
  } else {
    Serial.printf("%u %s\n", status, field(answer, "error").c_str());
  }
}

// Returns at once. The reply arrives later, inside tick(), however long the path takes.
static void reserve(const char *id, int qty, void (*next)()) {
  const std::string order = "{\"id\":\"" + std::string(id) +
                            "\",\"part\":\"belt-a42\",\"qty\":" + std::to_string(qty) + "}";
  const hop::SendResult sent = node.request(
      kServerCode, "parts/orders", "reserve", order,
      [next](const hop::ServiceResponse &response) {
        print(response);
        if (next != nullptr) {
          next();
        }
      });
  if (!sent.accepted()) {
    Serial.println("not sent: check the contact code");
  }
}

static void secondOrder() { reserve("van-7-2", 4, nullptr); }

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
}

void loop() {
  node.tick(static_cast<uint32_t>(millis())); // reply callbacks run inside tick()

  if (linked && !peer.connected()) {
    node.linkDown(linkId);
    peer.stop();
    linked = false;
  }
  if (!linked && node.ready() && peer.connect(kServerHost, kServerPort)) {
    received.clear();
    linked = node.linkUp(++linkId, hop::LinkRole::Dialer) == hop::OperationStatus::Ok;
  }
  if (linked) {
    receiveFrames();
  }
  if (node.ready() && !ordered) {
    ordered = true;
    reserve("van-7-1", 2, secondOrder);
  }
  delay(10);
}
