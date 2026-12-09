#!/bin/bash
# script for generating main and sensor configuration files for temperature sensors
# based on provided map file

set -euo pipefail

configDir="include"
sensorOutputFile="tempMeterSensors.yml"
calibrationOutputFile="tempMeterCalibration.yml"
controlOutputFile="tempMeterControl.yml"
mainOutputFile="tempMeterMain.yml"
mainTemplateFile="tempmeter.yml.template"
deviceName="tempmeter"

#######################################
# Displays usage information for the script
# Arguments:
#   None
# Outputs:
#   Writes usage instructions to stdout
#######################################
function usage(){
    echo "Usage:"
    echo "$0 -c <config_map_filename> [-d device_name] [-m main_output_file] [-s sensors_output_file] [-k] [-f]"
    echo
    echo "  -k  generate per-sensor calibration offset entities and enable the offset filter"
    echo "  -f  force overwrite of existing output files without prompting"
    echo
    echo "example:"
    echo "$0 -c ./config-h1env1.map"
    echo "$0 -c ./config-h1env1.map -d h1env1 -m h1env1-main.yml -k -f"
}

#######################################
# Generates sensor configuration entries and (optionally) calibration settings
# from a provided map file
# Globals:
#   None
# Arguments:
#   $1 - Input map file path
#   $2 - Output sensors configuration file path
#   $3 - Output calibration configuration file path; empty disables calibration
#   $4 - Output polling-control configuration file path
# Outputs:
#   Writes sensor, polling-control (and, when enabled, calibration) configs
#######################################
function genSensorEntries() {
    local mapFile="$1"
    local sensorFile="$2"
    local calibrationFile="${3:-}"   # empty => calibration disabled
    local controlFile="${4:-}"
    local updateCalls=""             # accumulated id(<sensor>).update(); lines

    mkdir -p "$(dirname "$sensorFile")"
    true > "$sensorFile"
    if [ -n "$calibrationFile" ]
        then
            mkdir -p "$(dirname "$calibrationFile")"
            # calibration entities are pulled in as a package, so the file
            # carries its own top-level "number:" key (merged with control's)
            printf '%s\n\n' "number:" > "$calibrationFile"
    fi

    while read -r sensorName sensorAddress busId _
      do
        # the offset filter references the calibration number entity,
        # so only emit it (uncommented) when calibration is enabled
        local offsetLine="    # - offset: !lambda return id(${sensorName}_calibration).state;"
        if [ -n "$calibrationFile" ]
            then
                offsetLine="    - offset: !lambda return id(${sensorName}_calibration).state;"
        fi

        # polling is driven by the runtime interval ticker (see control file),
        # so each sensor is set to never auto-poll and is given an id to update
        tee -a "$sensorFile" << EOF
# Temperature sensor: $sensorName
- platform: dallas_temp
  address: $sensorAddress
  name: $sensorName
  id: $sensorName
  update_interval: never
  one_wire_id: $busId
  device_class: temperature
  state_class: measurement
  unit_of_measurement: °C
  accuracy_decimals: 1
  filters:
    - filter_out: NaN
    # reject implausible readings outside the 0.0-100.0 °C range
    - lambda: |-
        if (x < 0.0 || x > 100.0) return {};
        return x;
    - sliding_window_moving_average:        # ESPHome's "average" filter
        window_size: 5
        send_every: 2
        send_first_at: 1
$offsetLine

EOF

        updateCalls="${updateCalls}            id(${sensorName}).update();"$'\n'

        if [ -n "$calibrationFile" ]
            then
                tee -a "$calibrationFile" << EOF
  # Calibration for sensor: $sensorName
  - platform: template
    name: "$sensorName calibration"
    id: ${sensorName}_calibration
    min_value: -1.0
    max_value: 1.0
    step: 0.1
    icon: 'mdi:thermometer-lines'
    restore_value: true
    initial_value: 0.0
    optimistic: true
    unit_of_measurement: '°C'

EOF
        fi

## strip comments from config file:
# <(sed -e 's/[[:space:]]*#.*// ; /^[[:space:]]*$/d' "$configfile")
    done < <(sed -e 's/[[:space:]]*#.*// ; /^[[:space:]]*$/d' "$mapFile")

    # polling-control config: a Home Assistant-adjustable "Update Interval"
    # number plus a 1s ticker that polls every sensor when the interval elapses
    if [ -n "$controlFile" ]
        then
            mkdir -p "$(dirname "$controlFile")"
            cat > "$controlFile" << EOF
# Runtime-adjustable polling interval, controllable from Home Assistant.
# Defaults to \${updateInterval}s and keeps working with no HA connected:
# the value is stored on the device and restored across reboots.
number:
  - platform: template
    name: \$deviceName Update Interval
    id: update_interval_seconds
    icon: 'mdi:timer-cog'
    entity_category: config
    min_value: 5
    max_value: 600
    step: 5
    initial_value: \${updateInterval}
    restore_value: true
    optimistic: true
    unit_of_measurement: s
    mode: box

# 1s ticker: poll every sensor once the configured number of seconds elapses.
interval:
  - interval: 1s
    then:
      - lambda: |-
          static uint32_t elapsed = 0;
          if (++elapsed >= (uint32_t) id(update_interval_seconds).state) {
            elapsed = 0;
$updateCalls          }
EOF
    fi
}

function replaceBusIds () {
    local configMapFile="$1"
    local mainFile="$2"
    local maxBuses=4   # number of one_wire bus blocks defined in the template
    local i=1
    # assign each unique bus id from the map (alphabetically) to a GPIO pin
    for bus in $(sed -e 's/[[:space:]]*#.*// ; /^[[:space:]]*$/d' "$configMapFile"|awk '{print $3}'|sort|uniq)
        do
            if [ "$i" -gt "$maxBuses" ]; then
                echo "Warning: map defines more than $maxBuses unique buses; '$bus' has no one_wire block in the template and its sensors will fail to compile." >&2
                break
            fi
            sed -i "s|replaceMeWithBusId${i}|$bus|g" "$mainFile"
            ((i++))
    done
    # drop any one_wire bus blocks that were not assigned to a sensor
    while [ "$i" -le "$maxBuses" ]
        do
            sed -i "/# bus ${i} connected/,/id: replaceMeWithBusId${i}/d" "$mainFile"
            ((i++))
    done
}

# check if input variables are provided, exit if not
if [ $# -eq 0 ] ; then
        usage
        exit 1
fi

# Initialize variables (empty defaults so `set -u` is satisfied when flags are omitted)
sensorOutFile=""
mainOutFile=""
configMap=""
devOutName=""
forceFlag=false
calibrationFlag=false

# Read command line options
OPTIND=1         # Reset in case getopts has been used previously in the shell.
while getopts ":hkc:d:s:m:f" opt; do
    case "$opt" in
    c)  configMap="$OPTARG"
        ;;
    d)  devOutName="$OPTARG"
        ;;
    s)  sensorOutFile="$OPTARG"
        ;;
    m)  mainOutFile="$OPTARG"
        ;;
    f)  forceFlag=true
        ;;
    k)  calibrationFlag=true
        ;;
    h)  usage
        exit 0
        ;;
    :)  echo "Option -$OPTARG requires an argument." >&2
        usage
        exit 2
        ;;
    *)  echo "Invalid option: -$OPTARG" >&2
        usage
        exit 2
        ;;
    esac
done
shift $((OPTIND-1))

# If configmap is not provided, exit
if [ -z "$configMap" ]
    then
        echo "Configuration map file not provided" >&2
        usage
        exit 3
fi

# Validate that required input files exist and are readable
if [ ! -r "$configMap" ]
    then
        echo "Configuration map file not found or not readable: $configMap" >&2
        exit 3
fi
if [ ! -r "$mainTemplateFile" ]
    then
        echo "Main template file not found or not readable: $mainTemplateFile" >&2
        exit 3
fi

#check if (devicename|sensor) output filename is provided, if yes, overwrite the default
[ -z "$devOutName" ] || deviceName="$devOutName"
[ -z "$sensorOutFile" ] || sensorOutputFile="$sensorOutFile"

# assemble output files full paths
sensorOutputPath="$configDir/$deviceName-$sensorOutputFile"
calibrationOutputPath="$configDir/$deviceName-$calibrationOutputFile"
controlOutputPath="$configDir/$deviceName-$controlOutputFile"
# -m sets the main output path verbatim; otherwise default to "<device>-<default>"
if [ -n "$mainOutFile" ]
    then
        mainOuputPath="$mainOutFile"
    else
        mainOuputPath="$deviceName-$mainOutputFile"
fi
# ensure the main output directory exists (-m may point into a subdirectory)
mkdir -p "$(dirname "$mainOuputPath")"

# calibration output path passed to genSensorEntries only when -k is set (empty disables it)
calibrationArg=""
if $calibrationFlag
    then
        calibrationArg="$calibrationOutputPath"
fi

## debug output of variables
# echo "sensorOutFile=$sensorOutFile"
# echo "sensorOutputFile=$sensorOutputFile"
# echo "sensorOutputPath=$sensorOutputPath"
# echo "calibrationOutputFile=$calibrationOutputFile"
# echo "calibrationOutputPath=$calibrationOutputPath"
# echo "mainOuputPath=$mainOuputPath"
# echo "deviceName=$deviceName"
# echo "configMap=$configMap"

# check if config overwrite is forced
if $forceFlag
    then
        # overwrite forced, generate file
        # genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$calibrationOutputPath"
        genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$controlOutputPath"
        cp -f "$mainTemplateFile" "$mainOuputPath"
    else
        # check if sensors config file exist and not empty, if yes - ask for overwrite
        if [ -s "$sensorOutputPath" ]
            then
                # ask confirmation for file overwrite
                read -p "$sensorOutputPath exists and it's not empty. Are you sure you want to overwrite it? (y/n) :" -n 1 -r
                echo
                if [[ $REPLY =~ ^[Yy]$ ]]
                    then
                        # genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$calibrationOutputPath"
                        genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$controlOutputPath"
                fi
            else
                # if file does not exists or empty, generate it
                # genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$calibrationOutputPath"
                genSensorEntries "$configMap" "$sensorOutputPath" "$calibrationArg" "$controlOutputPath"
        fi

        # check if main config file exist and not empty, if yes - ask for overwrite
        if [ -s "$mainOuputPath" ]
            then
                # ask confirmation for file overwrite
                read -p "$mainOuputPath exists and it's not empty. Are you sure you want to overwrite it? (y/n) :" -n 1 -r
                echo
                if [[ $REPLY =~ ^[Yy]$ ]]
                    then
                        cp -f "$mainTemplateFile" "$mainOuputPath"
                fi
            else
                # if file does not exists or empty, generate it
                cp "$mainTemplateFile" "$mainOuputPath"
        fi
fi

# replace device name and config file paths in the generated main controller configuration
sed -i "s|replaceMeWithDeviceName|$deviceName|g" "$mainOuputPath"
sed -i "s|replaceMeWithSensorsDefinitionPath|$sensorOutputPath|g" "$mainOuputPath"
# wire in the always-present polling-control package
sed -i "s|replaceMeWithControlDefinitionPath|$controlOutputPath|g" "$mainOuputPath"

# enable or strip the calibration package include in the main config
if $calibrationFlag
    then
        # uncomment the placeholder line and wire in the calibration file path
        sed -i 's|^  #calibration: !include replaceMeWithCalibrationsDefinitionPath|  calibration: !include replaceMeWithCalibrationsDefinitionPath|' "$mainOuputPath"
        sed -i "s|replaceMeWithCalibrationsDefinitionPath|$calibrationOutputPath|g" "$mainOuputPath"
    else
        # remove the commented calibration placeholder line entirely
        sed -i '/per-sensor calibration offsets/d; /replaceMeWithCalibrationsDefinitionPath/d' "$mainOuputPath"
fi

# replace bus IDs in the generated main controller configuration
replaceBusIds "$configMap" "$mainOuputPath"