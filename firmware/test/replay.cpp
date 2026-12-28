// Replays sniffer CSV logs (time_s,id,extended,rtr,len,data_hex) through the
// firmware's car::State decoder and prints every decoded event with its time.
//   c++ -std=c++17 -I ../carlights replay.cpp -o replay && ./replay log.csv
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "carstate.h"

static double now_s;
static void ev(const char *t) { printf("%9.3f  %s\n", now_s, t); }

int main(int argc, char **argv) {
  for (int a = 1; a < argc; a++) {
    FILE *f = fopen(argv[a], "r");
    if (!f) { perror(argv[a]); return 1; }
    printf("== %s\n", argv[a]);
    car::State st;
    char line[256];
    fgets(line, sizeof line, f);  // header
    while (fgets(line, sizeof line, f)) {
      char idhex[16], ext[8], rtr[8], data[40] = "";
      int len;
      if (sscanf(line, "%lf,%15[^,],%7[^,],%7[^,],%d,%39[0-9A-Fa-f]", &now_s, idhex, ext, rtr, &len, data) < 5) continue;
      uint8_t d[8] = {};
      for (int i = 0; i < len && i < 8 && data[2 * i]; i++) {
        char b[3] = {data[2 * i], data[2 * i + 1], 0};
        d[i] = (uint8_t)strtoul(b, nullptr, 16);
      }
      bool extended = ext[0] == '1' || ext[0] == 'T' || ext[0] == 't';
      if (rtr[0] == '1' || rtr[0] == 'T' || rtr[0] == 't') continue;
      st.apply((uint32_t)strtoul(idhex, nullptr, 16), extended, d, (uint8_t)len, ev);
    }
    fclose(f);
  }
}
