# Water heater / ambient temperature monitoring

ESPHome configuration for an **Olimex ESP32-POE** reading multiple 1-Wire
(DS18B20) temperature sensors spread across up to **4 separate 1-Wire buses**,
publishing readings over MQTT (with Home Assistant discovery) for storage in
InfluxDB.

## Hardware

- **Board:** Olimex ESP32-POE (`esp32-poe`, ESP-IDF framework)
- **Network:** Ethernet via the on-board LAN8720 PHY (see `include/ethernet.yml`)
- **1-Wire buses:** up to 4 buses on the free GPIOs below. These pins do not
  conflict with the Ethernet RMII / MDC / MDIO / PHY-power pins.

  | bus  | GPIO   |
  |------|--------|
  | bus1 | GPIO13 |
  | bus2 | GPIO16 |
  | bus3 | GPIO32 |
  | bus4 | GPIO33 |

Add a 4.7 kΩ pull-up between the data line and 3.3 V on each bus.

## Layout

- `tempmeter.yml.template` — main ESPHome config template (board, ethernet,
  packages, one_wire buses). Placeholders are filled in by the generator.
- `generateTempSensorEntries.sh` — generates the per-device main config, the
  sensor list, and the polling-control file from a map file (and optional
  calibration entities with `-k`).
- generated `include/<device>-tempMeterControl.yml` — the runtime-adjustable
  polling interval (a Home Assistant `number`) plus the 1 s ticker that polls
  the sensors. Always generated and pulled in as a package.
- `include/` — reusable packages (ethernet, mqtt, ota, time, web_server,
  logger, wifi, api) plus `secrets.yaml`.
- `include/example.map` — example sensor map file documenting the format.
- `include/scrts-template.yaml` — template for `secrets.yaml`.

## Setup

1. Copy the secrets template and fill in your values:

   ```bash
   cp include/scrts-template.yaml include/secrets.yaml
   ```

   `timezone` must be an IANA name (e.g. `Europe/Sofia`), not an abbreviation.

2. Create a sensor **map file** (see `include/example.map`). Format, one sensor
   per line, whitespace separated; `#` comments and blank lines are ignored:

   ```
   <sensorName>   <1wireAddress>        <busId>
   boilerTop      0x1c0000031edd2a28    bus1
   boilerBottom   0x8a01234567890abc    bus2
   ```

   Bus ids are mapped to GPIO pins **alphabetically**: the first unique bus id
   becomes GPIO13, the next GPIO16, etc. Unused buses are dropped automatically.

   To discover sensor addresses, flash a config with a `one_wire` bus and read
   the ROM addresses printed in the ESPHome logs.

## Generate the config

Run from the project root (the script writes the sensor list into `include/`):

```bash
./generateTempSensorEntries.sh -c include/example.map -d boilerhouse -f
```

Options:

- `-c <file>` map file (required)
- `-d <name>` device name (default `tempmeter`)
- `-m <file>` main output file path (used as-is; default `<device>-tempMeterMain.yml`)
- `-s <file>` sensors output filename suffix (after `include/<device>-`)
- `-k`        generate per-sensor calibration offset entities and enable the
  offset filter
- `-f`        force overwrite without prompting

This produces `<device>-tempMeterMain.yml` (main config),
`include/<device>-tempMeterSensors.yml` (sensor list), and
`include/<device>-tempMeterControl.yml` (polling control).

## Polling interval and filtering

- **Update interval (runtime-adjustable from HA).** Each sensor is set to
  `update_interval: never`; instead a 1 s `interval:` ticker polls all sensors
  once the configured number of seconds has elapsed. The interval is exposed as
  an `Update Interval` `number` entity (5–600 s) you can change live from Home
  Assistant. It defaults to the `updateInterval` substitution (60 s), is stored
  on the device (`restore_value`), and keeps working with no HA connected.
- **Filters** (applied per sensor, in order):
  - `filter_out: NaN` — drop failed reads.
  - a range gate that **rejects readings below 0.0 °C or above 100.0 °C**.
  - `sliding_window_moving_average` (window 5, send every 2) — smoothing.
  - with `-k`, an `offset` from the per-sensor calibration `number`.

With `-k`, it additionally writes
`include/<device>-tempMeterCalibration.yml` — a `number` template entity per
sensor (±1.0 °C, 0.1 °C steps, restored across reboots) — and wires it into the
main config so each sensor reading is offset by its calibration value. Adjust
the offsets at runtime from Home Assistant. Without `-k` the offset filter stays
commented out and no calibration entities are generated.

## Validate / compile / flash

Using the official ESPHome container via podman:

```bash
# validate
podman run --security-opt label=disable --rm -v "${PWD}":/config \
  esphome/esphome config <device>-tempMeterMain.yml

# compile
podman run --security-opt label=disable --rm -v "${PWD}":/config \
  esphome/esphome compile <device>-tempMeterMain.yml
```

After the first wired flash, subsequent updates can be pushed OTA (password in
`secrets.yaml`).
