// Just enough of the Arduino core to type-check the examples on a host.
// Declarations only: nothing here is linked or run.
#ifndef HOP_EMBEDDED_STUB_ARDUINO_H
#define HOP_EMBEDDED_STUB_ARDUINO_H

#include <cstddef>
#include <cstdint>
#include <ctime>

constexpr int HIGH = 1;
constexpr int LOW = 0;
constexpr int INPUT_PULLUP = 5;
constexpr int HEX = 16;

unsigned long millis();
void delay(unsigned long milliseconds);
void pinMode(int pin, int mode);
int digitalRead(int pin);
void configTime(long gmt_offset, int daylight_offset, const char *first,
                const char *second);
bool getLocalTime(struct tm *info, unsigned long timeout_ms);

struct IPAddress {};

class HardwareSerial {
public:
  void begin(unsigned long baud);
  void print(const char *text);
  void print(const IPAddress &address);
  void print(int value, int base);
  void println();
  void println(const char *text);
  void printf(const char *format, ...) __attribute__((format(printf, 2, 3)));
};

extern HardwareSerial Serial;

#endif
