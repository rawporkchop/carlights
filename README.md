# OEM+ Footwell Lighting for an 11th-Gen Civic Si

_My Project for Winter Break 2026-27._

I wanted OEM+ footwell lights in my 11th-gen Honda Civic Si. If anyone has been in the Si, they would know its pitch black in there. And it does not help that I have dark tints.

<p align="center">
  <img src="assets/board.jpeg" alt="Project board" width="248">
  &nbsp;
  <img src="assets/ledstrips.jpeg" alt="LED strips" width="440">
</p>

<p align="center">
    <img src="assets/footlights.jpeg" alt="Footwell" width="700">
</p>


## A brief introduction

My previous mechanic experience on cars was on my 1985 Volvo 245. That car is old, and it does not have any _real_ interface to talk to the ECU. My projects were primarily mechanical. (R12 AC from scratch, idle control valve, etc). My first thought, then, was to hook relays and fader modules to the dome-light, so that my footwell LEDs would turn on when I opened the door. My dad, confused to what I was doing, walked in and asked why a CS major was working with analog.

## The part where things went wrong

I want to be honest about this section, because it's the part worth reading.

### Mistake 1: the OBD port

<img src="assets/harness.jpeg" alt="Harness" width="150" align="right" hspace="12">Claude pointed me in the direction of using the CAN bus lines in the OBD-ii port, which I thought was a great idea. A digital car should use digital electronics. But I did not know that the OBD-ii port in the 11th-gen Civic Si was gateway filtered. So when I tried to skip steps and reading the bytes from the car, I recieved nothing. No packets. So I had to step back and make progress incrementally. I tried plugging raw wires into the OBD port but still nothing. I wrote python scripts to bypass _SavvyCan_, the software I was using, and still nothing.

<br clear="right">

<img src="assets/canreader.jpeg" alt="CAN reading module" width="150" align="right" hspace="12">So what do you do when you can't read the information from the car? You sniff the data from inside it. Obviously, tapping into raw car communication lines is dangerous, so I thought that I would protect against harm by only using my CAN reader in read-only mode.

<br clear="right">

### Mistake 2: "silent mode" that wasn't

Cutting into raw data lines, (which took forever to find with manual probing to find wires that matched the CAN voltage and resistance profile), I connected my CAN reader module and used _SavvyCan_ in read-only mode. But the moment that I established the connection, my car was bricked. I learned the hard way that in high-stakes scenarios, I cannot simply just trust that software does what it promises. My dash cluster filled with warning lights (yes, the check-engine light came on and my heart sunk). Luckily, it was temporary, and when I unplugged the module everything went back to normal. The silver-lining of that mishap was that I struck gold. I found the CAN lines!

So I read the CANable firmware source instead of trusting the command docs. The read-only command sets a monitoring mode, but the open command that comes after it **forces the controller back into normal mode** right before it starts. Silent mode, as written in that firmware version, never actually takes effect. 

I forked and fixed the read-only flag in firmware, and added confirmation packets to visually verify that the board was in read-only mode (yes I was traumatized).

> My verdict was that the CAN reader sent some sort of handshake packet to the CAN bus lines and caused a failed checksum, flagging all of the peripheral modules with error.


## The fix: read-only by hardware, not by promise

After those two incidents, "the software says it won't transmit" wasn't good enough. The final design is **read-only in hardware**:

- The SN65HVD230 transceiver's **transmit pin (CTX) is tied directly to 3.3V**. That holds the transmitter in its recessive (idle) state permanently. Whatever the firmware does, the chip *physically cannot* drive the bus.
- The transceiver board's **120Ω termination resistor is removed**, because the car's bus is already terminated at both ends.
- The tap is a **short twisted pair**, landed on a screw terminal (TB2) so the wires are never strained on the module's pins.

Before I retested in the car, I mocked real CAN bus lines with an ESP32 sending frames on a test bus, with the sniffer receiving them while the sender reported *no acknowledgement*. That's how you know a listener is truly silent.


## What I'd tell someone starting this build

1. **Listen before you talk, and on a car, never talk.** Make your CAN tap read-only *in hardware*. A software flag can be wrong, and mine was.
2. **Don't trust a command name. Read the source** when the stakes are a moving vehicle.
4. **Build incrementally.** A blink test that fails teaches you more than a full firmware that fails.
5. **Leave yellow (SRS) connectors alone,** and do wiring with the car off.
6. **Put the protection on before the cleverness.** A fuse, a TVS and a diode cost a few dollars.
7. **Measure the parked current.** "It sleeps" and "it draws nothing" are different claims.
8. **Test the thing you're shipping.** A test that exercises an older code path can pass while the new one is broken.

---

That's the build: OEM+ lighting, a read-only tap, and a car that never knows the lights are listening.

*Hardware: ESP32-C3 SuperMini, SN65HVD230, FQP30N06L MOSFETs, RGBW 12V LED strips, low-quiescent 3.3V buck regulator, capacitors, resistors and diodes*

<p align="center">
  <img src="assets/footwell.jpeg" alt="LED strip installed in the footwell" width="440">
</p>

---

*3D car in the app: based on "honda civic" (https://sketchfab.com/3d-models/honda-civic-81317a396a1947d48fa17d1c1cb20108) by ItsDiyor (https://sketchfab.com/ItsDiyor), licensed under CC-BY-4.0 (http://creativecommons.org/licenses/by/4.0/). Modified; see [tools/civic-model](tools/civic-model).*
