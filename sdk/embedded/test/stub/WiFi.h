// Just enough of the ESP32 WiFi library to type-check the examples on a host.
#ifndef HOP_EMBEDDED_STUB_WIFI_H
#define HOP_EMBEDDED_STUB_WIFI_H

#include <Arduino.h>

constexpr int WL_CONNECTED = 3;

struct WiFiClass {
  void begin(const char *name, const char *password);
  int status();
  IPAddress localIP();
};

extern WiFiClass WiFi;

class WiFiClient {
public:
  explicit operator bool();
  bool connect(const char *host, uint16_t port);
  bool connected();
  int available();
  int read(uint8_t *buffer, size_t size);
  size_t write(const uint8_t *buffer, size_t size);
  void stop();
};

class WiFiServer {
public:
  explicit WiFiServer(uint16_t port);
  void begin();
  WiFiClient available();
};

#endif
